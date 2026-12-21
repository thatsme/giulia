defmodule Giulia.Knowledge.Metrics do
  @moduledoc """
  Quantitative code metrics for the Knowledge Graph.

  Heatmap, change risk, god module detection, dead code analysis,
  coupling scores, and cached metric orchestration. All functions are
  stateless — they take a `%Graph{}` and/or `project_path` and return
  computed metrics.

  Extracted from `Knowledge.Analyzer` (Build 108).
  """

  # ============================================================================
  # Heatmap (Composite module health score)
  # ============================================================================

  @spec heatmap(Graph.t(), String.t()) :: {:ok, map()}
  def heatmap(graph, project_path) do
    all_asts = Giulia.Context.Store.all_asts(project_path)
    coupling_map = build_coupling_map(all_asts)
    heatmap_with_coupling(graph, project_path, all_asts, coupling_map)
  end

  @doc false
  @spec heatmap_with_coupling(term(), String.t(), map(), map()) :: list()
  def heatmap_with_coupling(graph, project_path, all_asts, coupling_map) do
    # Module -> file lookup
    module_files =
      all_asts
      |> Enum.flat_map(fn {path, data} ->
        Enum.map(data[:modules] || [], fn m -> {m.name, path} end)
      end)
      |> Map.new()

    # Reference-based test detection (slice E2): walk every *_test.exs file
    # under <project>/test/ once and collect every project module mentioned
    # via alias/use/import/@behaviour/qualified-call/struct/MFA/capture.
    # `has_test` for a module is then a MapSet membership check — a module
    # integration-tested under any test filename is correctly counted as
    # tested, eliminating the file-naming false negative that inflated
    # yellow zones on every library codebase tested. Fallback to the
    # filename-based detector remains for projects with non-standard test
    # directory layouts that this set wouldn't catch.
    test_refs = Giulia.Knowledge.TestReferences.referenced_modules(project_path)

    # One walk of test/ for the filename-based fallback, instead of up to
    # three globs (one a full-tree `test/**`) per module.
    test_index = Giulia.Knowledge.TestFiles.test_file_index(project_path)

    # Get all module vertices
    module_vertices =
      Enum.filter(Graph.vertices(graph), fn v -> :module in Graph.vertex_labels(graph, v) end)

    # Compute per-module scores
    modules =
      module_vertices
      |> Enum.map(fn mod ->
        path = Map.get(module_files, mod)

        # Factor 1: Centrality (in-degree)
        centrality_val = length(Graph.in_neighbors(graph, mod))

        # Factor 2: Complexity — the file's estimate stored at extraction
        # (`Giulia.AST.Analysis.estimate_complexity/1`), not a re-parse.
        complexity =
          case path && Map.get(all_asts, path) do
            %{} = data -> Map.get(data, :complexity, 0)
            _ -> 0
          end

        # Factor 3: Test coverage. Reference-based check first; falls back
        # to filename-based detector if the test-references set didn't
        # surface this module (covers projects with non-mirroring test
        # layouts where neither approach catches everything).
        has_test =
          MapSet.member?(test_refs, mod) or
            (path != nil and Giulia.Knowledge.TestFiles.has_test_file_in?(path, test_index))

        # Factor 4: Max coupling
        max_coupling = Map.get(coupling_map, mod, 0)

        # Normalize each factor to 0-100. Caps + missing-test factor are
        # config-driven; see priv/config/scoring.json and ScoringConfig.
        norm = Giulia.Knowledge.ScoringConfig.heatmap_normalization()
        weights = Giulia.Knowledge.ScoringConfig.heatmap_weights()
        zones_cfg = Giulia.Knowledge.ScoringConfig.heatmap_zones()

        norm_centrality = trunc(min(centrality_val / norm.centrality_cap * 100, 100))
        norm_complexity = trunc(min(complexity / norm.complexity_cap * 100, 100))
        norm_test = if has_test, do: 0, else: norm.missing_test_factor
        norm_coupling = trunc(min(max_coupling / norm.coupling_cap * 100, 100))

        # Weighted composite
        score =
          trunc(
            norm_centrality * weights.centrality +
              norm_complexity * weights.complexity +
              norm_test * weights.test_coverage +
              norm_coupling * weights.coupling
          )

        zone =
          cond do
            score >= zones_cfg.red_min -> "red"
            score >= zones_cfg.yellow_min -> "yellow"
            true -> "green"
          end

        %{
          module: mod,
          score: score,
          zone: zone,
          breakdown: %{
            complexity: complexity,
            centrality: centrality_val,
            max_coupling: max_coupling,
            has_test: has_test
          },
          file: path || "unknown"
        }
      end)
      |> Enum.sort_by(fn m -> -m.score end)

    zones = Enum.frequencies_by(modules, & &1.zone)

    {:ok,
     %{
       modules: modules,
       count: length(modules),
       zones: %{
         red: Map.get(zones, "red", 0),
         yellow: Map.get(zones, "yellow", 0),
         green: Map.get(zones, "green", 0)
       }
     }}
  end

  # ============================================================================
  # Change Risk Score
  # ============================================================================

  @spec change_risk(Graph.t(), String.t()) :: {:ok, map()}
  def change_risk(graph, project_path) do
    all_asts = Giulia.Context.Store.all_asts(project_path)
    coupling_map = build_coupling_map(all_asts)
    change_risk_with_coupling(graph, project_path, all_asts, coupling_map)
  end

  @doc false
  @spec change_risk_with_coupling(term(), String.t(), map(), map()) :: list()
  def change_risk_with_coupling(graph, _project_path, all_asts, coupling_map) do
    # Build module -> file lookup
    module_files =
      all_asts
      |> Enum.flat_map(fn {path, data} ->
        Enum.map(data[:modules] || [], fn m -> {m.name, path} end)
      end)
      |> Map.new()

    # Get module vertices
    module_vertices =
      Enum.filter(Graph.vertices(graph), fn v -> :module in Graph.vertex_labels(graph, v) end)

    modules =
      module_vertices
      |> Enum.map(fn mod ->
        # Fan-in / Fan-out
        fan_in = length(Graph.in_neighbors(graph, mod))
        fan_out = length(Graph.out_neighbors(graph, mod))

        # Centrality (already have)
        centrality_val = fan_in

        # Complexity from AST
        path = Map.get(module_files, mod)

        complexity =
          if path do
            case File.read(path) do
              {:ok, source} ->
                case Sourceror.parse_string(source) do
                  {:ok, ast} -> Giulia.AST.Processor.estimate_complexity(ast)
                  _ -> 0
                end

              _ ->
                0
            end
          else
            0
          end

        # Function count + API surface
        {public, private} =
          case path do
            nil ->
              {0, 0}

            _ ->
              all_asts_data = Map.get(Map.new(all_asts), path, %{})
              functions = all_asts_data[:functions] || []

              pub =
                Enum.count(functions, fn f ->
                  f.type in [:def, :defmacro, :defdelegate, :defguard]
                end)

              priv = Enum.count(functions, fn f -> f.type in [:defp, :defmacrop, :defguardp] end)
              {pub, priv}
          end

        total_funcs = public + private
        api_ratio = if total_funcs > 0, do: public / total_funcs, else: 0.0

        # Max coupling to any single module
        max_coupling = Map.get(coupling_map, mod, 0)

        # ===== COMPOSITE SCORE =====
        # Component weights + centrality divisor are config-driven; see
        # priv/config/scoring.json and ScoringConfig.change_risk/0.
        cr = Giulia.Knowledge.ScoringConfig.change_risk()
        api_penalty = trunc(Float.round(api_ratio * total_funcs, 0))

        base =
          complexity * cr.weights.complexity +
            fan_out * cr.weights.fan_out +
            max_coupling * cr.weights.max_coupling +
            api_penalty +
            total_funcs * cr.weights.total_funcs

        multiplier = 1 + centrality_val / cr.centrality_divisor

        score = trunc(base * multiplier)

        %{
          module: mod,
          score: score,
          breakdown: %{
            centrality: centrality_val,
            complexity: complexity,
            fan_in: fan_in,
            fan_out: fan_out,
            max_coupling: max_coupling,
            public_functions: public,
            private_functions: private,
            api_ratio: Float.round(api_ratio, 2)
          },
          file: path || "unknown"
        }
      end)
      |> Enum.sort_by(fn m -> -m.score end)
      |> Enum.take(Giulia.Knowledge.ScoringConfig.change_risk().top_n)

    {:ok, %{modules: modules, count: length(modules)}}
  end

  # ============================================================================
  # God Module Detection
  # ============================================================================

  @spec god_modules(Graph.t(), String.t()) :: {:ok, map()}
  def god_modules(graph, project_path) do
    all_asts = Giulia.Context.Store.all_asts(project_path)
    god_modules_impl(graph, project_path, all_asts)
  end

  @doc false
  @spec god_modules_impl(term(), String.t(), map()) :: list()
  def god_modules_impl(graph, _project_path, all_asts) do
    modules =
      all_asts
      |> Enum.flat_map(fn {path, data} ->
        modules = data[:modules] || []
        functions = data[:functions] || []

        case modules do
          [mod | _] ->
            module_name = mod.name
            func_count = length(functions)

            # Get complexity from AST
            complexity =
              case File.read(path) do
                {:ok, source} ->
                  case Sourceror.parse_string(source) do
                    {:ok, ast} -> Giulia.AST.Processor.estimate_complexity(ast)
                    _ -> 0
                  end

                _ ->
                  0
              end

            # Get centrality from graph
            centrality_val =
              case Giulia.Knowledge.Topology.centrality(graph, module_name) do
                {:ok, %{in_degree: in_deg}} -> in_deg
                _ -> 0
              end

            # God module score: weighted combination. Weights are config-
            # driven; see priv/config/scoring.json and ScoringConfig.
            gm = Giulia.Knowledge.ScoringConfig.god_modules()

            score =
              func_count * gm.weights.func_count +
                complexity * gm.weights.complexity +
                centrality_val * gm.weights.centrality

            [
              %{
                module: module_name,
                functions: func_count,
                complexity: complexity,
                centrality: centrality_val,
                score: score,
                file: path
              }
            ]

          _ ->
            []
        end
      end)
      |> Enum.sort_by(fn m -> -m.score end)
      |> Enum.take(Giulia.Knowledge.ScoringConfig.god_modules().top_n)

    {:ok, %{modules: modules, count: length(modules)}}
  end

  # ============================================================================
  # Isolated Complexity
  # ============================================================================

  @doc """
  Heatmap modules with high complexity but few callers: a complexity of at
  least `min_complexity` and a fan-in (modules depending on them) of at
  most `max_fan_in`. Complex code nothing much relies on is a candidate for
  simplification or removal; the inverse, simple code many modules use, is
  a healthy utility.

  `complexity` is the module's own: the sum over its functions
  (`module_complexity`, `%{module => complexity}`). The heatmap's
  complexity is its file's, shared by every module the file defines, so a
  small module next to a large one would inherit the large one's.
  Modules in `excluded_files` (test files) are left out. Sorted by
  complexity, highest first.
  """
  @spec isolated_complexity([map()], %{String.t() => non_neg_integer()}, map(), MapSet.t()) ::
          [map()]
  def isolated_complexity(heatmap_modules, module_complexity, config, excluded_files) do
    heatmap_modules
    |> Enum.reject(&MapSet.member?(excluded_files, &1.file))
    |> Enum.map(&Map.put(&1, :own_complexity, Map.get(module_complexity, &1.module, 0)))
    |> Enum.filter(fn m ->
      m.own_complexity >= config.min_complexity and m.breakdown.centrality <= config.max_fan_in
    end)
    |> Enum.map(fn m ->
      %{
        module: m.module,
        file: m.file,
        score: m.score,
        zone: m.zone,
        complexity: m.own_complexity,
        fan_in: m.breakdown.centrality,
        has_test: m.breakdown.has_test
      }
    end)
    |> Enum.sort_by(&{-&1.complexity, &1.module})
  end

  # ============================================================================
  # Facade Detection
  # ============================================================================

  @private_kinds [:defp, :defmacrop, :defguardp]

  @doc """
  Shallow pass-through modules: no private functions, at least
  `min_fan_out` module dependencies, a total function complexity of at
  most `max_complexity`, and at least `min_delegation_ratio` of the public
  functions being delegations (a `defdelegate`, or a body that is a single
  call to a function of another module). `delegates_to` lists the modules
  each depends on; `delegation_depth` is the number of facades in the
  longest facade -> facade chain starting at it (1 when it delegates to no
  facade). A facade is not a defect in itself; a chain of them is
  indirection a request passes through before reaching real logic.

  `delegations` is given the files of the modules that pass the other
  checks and returns `%{module => %{public: n, delegating: n}}`
  (`delegations_in_files/1`); only those files are read.
  """
  @spec facades(Graph.t(), [map()], map(), ([String.t()] -> map())) :: [map()]
  def facades(graph, functions, config, delegations \\ &delegations_in_files/1) do
    shallow =
      functions
      |> Enum.group_by(& &1.module)
      |> Enum.flat_map(fn {module, funs} ->
        private = Enum.count(funs, &(&1.type in @private_kinds))
        complexity = Enum.sum_by(funs, &(Map.get(&1, :complexity) || 0))
        delegates_to = module_dependencies(graph, module)

        if private == 0 and length(funs) > 0 and length(delegates_to) >= config.min_fan_out and
             complexity <= config.max_complexity do
          [
            %{
              module: module,
              file: funs |> hd() |> Map.get(:file),
              private_functions: 0,
              fan_out: length(delegates_to),
              complexity: complexity,
              delegates_to: delegates_to
            }
          ]
        else
          []
        end
      end)

    counts = shallow |> Enum.map(& &1.file) |> Enum.uniq() |> delegations.()

    candidates =
      Enum.flat_map(shallow, fn facade ->
        case counts[facade.module] do
          %{public: public, delegating: delegating} when public > 0 ->
            ratio = delegating / public

            if ratio >= config.min_delegation_ratio,
              do: [
                Map.merge(facade, %{
                  public_functions: public,
                  delegation_ratio: Float.round(ratio, 2)
                })
              ],
              else: []

          _ ->
            []
        end
      end)

    by_module = Map.new(candidates, &{&1.module, &1})

    candidates
    |> Enum.map(
      &Map.put(&1, :delegation_depth, delegation_depth(&1.module, by_module, MapSet.new()))
    )
    |> Enum.sort_by(&{-&1.delegation_depth, -&1.fan_out, &1.module})
  end

  @doc """
  For each module defined in `files`: its public functions (distinct
  name/arity of `def` and `defdelegate`) and how many of them are
  delegations, every clause being a `defdelegate`, a single call to a
  function of another module, or a single pipe of an argument into one. A
  file that cannot be read or parsed contributes nothing.
  """
  @spec delegations_in_files([String.t()]) :: %{
          String.t() => %{public: non_neg_integer(), delegating: non_neg_integer()}
        }
  def delegations_in_files(files) do
    files
    |> Enum.flat_map(fn file ->
      with {:ok, source} <- File.read(file),
           {:ok, ast} <- Code.string_to_quoted(source) do
        module_definitions(ast, [])
      else
        _ -> []
      end
    end)
    |> Map.new(fn {module, defs} ->
      by_function = Enum.group_by(defs, &elem(&1, 0), &elem(&1, 1))
      delegating = Enum.count(by_function, fn {_fa, clauses} -> Enum.all?(clauses) end)
      {module, %{public: map_size(by_function), delegating: delegating}}
    end)
  end

  # [{module_name, [{{name, arity}, delegation?}]}] for every defmodule,
  # nested ones under their full name.
  defp module_definitions({:defmodule, _, [{:__aliases__, _, parts}, [do: body]]}, prefix) do
    name = Enum.join(prefix ++ Enum.map(parts, &to_string/1), ".")
    exprs = block_exprs(body)
    nested = Enum.flat_map(exprs, &module_definitions(&1, String.split(name, ".")))
    [{name, Enum.flat_map(exprs, &public_definition/1)} | nested]
  end

  defp module_definitions({:__block__, _, exprs}, prefix),
    do: Enum.flat_map(exprs, &module_definitions(&1, prefix))

  defp module_definitions(_other, _prefix), do: []

  defp block_exprs({:__block__, _, exprs}), do: exprs
  defp block_exprs(expr), do: [expr]

  defp public_definition({:defdelegate, _, [head | _]}) do
    case call_head(head) do
      {name, arity} -> [{{name, arity}, true}]
      nil -> []
    end
  end

  defp public_definition({:def, _, [head, [do: body]]}) do
    case call_head(head) do
      {name, arity} -> [{{name, arity}, delegation_body?(body)}]
      nil -> []
    end
  end

  defp public_definition({:def, _, [head]}) do
    case call_head(head) do
      {name, arity} -> [{{name, arity}, false}]
      nil -> []
    end
  end

  defp public_definition(_other), do: []

  defp call_head({:when, _, [head | _]}), do: call_head(head)
  defp call_head({name, _, args}) when is_atom(name) and is_list(args), do: {name, length(args)}
  defp call_head({name, _, ctx}) when is_atom(name) and is_atom(ctx), do: {name, 0}
  defp call_head(_other), do: nil

  defp delegation_body?({:__block__, _, [expr]}), do: delegation_body?(expr)

  defp delegation_body?({:|>, _, [{var, _, ctx}, call]}) when is_atom(var) and is_atom(ctx),
    do: remote_call?(call)

  defp delegation_body?(expr), do: remote_call?(expr)

  defp remote_call?({{:., _, [{:__aliases__, _, [:__MODULE__ | _]}, _fun]}, _, args})
       when is_list(args),
       do: false

  defp remote_call?({{:., _, [{:__aliases__, _, _}, fun]}, _, args})
       when is_atom(fun) and is_list(args),
       do: true

  defp remote_call?({{:., _, [module, fun]}, _, args})
       when is_atom(module) and is_atom(fun) and is_list(args),
       do: true

  defp remote_call?(_other), do: false

  defp module_dependencies(graph, module) do
    if Graph.has_vertex?(graph, module) do
      graph
      |> Graph.out_neighbors(module)
      |> Enum.filter(&(&1 != module and :module in Graph.vertex_labels(graph, &1)))
      |> Enum.sort()
    else
      []
    end
  end

  # Facades only; a module already on the chain ends it (cycles).
  defp delegation_depth(module, facades, seen) do
    deeper =
      facades[module].delegates_to
      |> Enum.filter(&(Map.has_key?(facades, &1) and not MapSet.member?(seen, &1)))
      |> Enum.map(&delegation_depth(&1, facades, MapSet.put(seen, module)))

    1 + Enum.max(deeper, fn -> 0 end)
  end

  # ============================================================================
  # Dead Code Detection
  # ============================================================================

  @doc """
  Functions defined at several arities where some arities are used and
  others are not: generalizations nobody uses. Each entry is one
  definition (`module`, `name`, `arity`) judged `used?` on its own arity.
  A function whose arities are all unused (plain dead code) or all used is
  not listed.
  """
  @spec unused_variants([map()]) :: [
          %{
            module: String.t(),
            function: String.t(),
            arities: [non_neg_integer()],
            called_arities: [non_neg_integer()]
          }
        ]
  def unused_variants(entries) do
    entries
    |> Enum.group_by(&{&1.module, &1.name})
    |> Enum.flat_map(fn {{module, name}, definitions} ->
      by_arity = Enum.group_by(definitions, & &1.arity, & &1.used?)
      arities = by_arity |> Map.keys() |> Enum.sort()
      called = Enum.filter(arities, fn arity -> Enum.any?(by_arity[arity]) end)

      if length(arities) > 1 and called != [] and called != arities,
        do: [%{module: module, function: name, arities: arities, called_arities: called}],
        else: []
    end)
    |> Enum.sort_by(&{&1.module, &1.function})
  end

  @spec dead_code(Graph.t(), String.t()) :: {:ok, map()}
  def dead_code(graph, project_path) do
    all_asts = Giulia.Context.Store.all_asts(project_path)
    dead_code_with_asts(graph, project_path, all_asts)
  end

  @doc """
  Dead code detection using pre-fetched ASTs.
  Same as `dead_code/2` but avoids a redundant `all_asts` fetch when called
  from `compute_cached_metrics/2`.
  """
  @spec dead_code_with_asts(Graph.t(), String.t(), map()) :: {:ok, map()}
  def dead_code_with_asts(graph, project_path, all_asts) do
    # Step 1: Get all defined functions
    all_functions = Giulia.Context.Store.Query.list_functions(project_path, nil)

    # Step 2: Build set of behaviour callback signatures per implementer module
    impl_callbacks = Giulia.Knowledge.Behaviours.collect_behaviour_callbacks(graph, project_path)

    # Step 3: Walk all ASTs to find every function call. A local call may
    # reach a function of a module the caller imports, explicitly or
    # through a `use` (`Giulia.Knowledge.ModuleImports`).
    imports_by_module = Giulia.Knowledge.ModuleImports.by_module(all_asts)

    called_functions =
      all_asts
      |> collect_all_calls()
      |> Giulia.Knowledge.ModuleImports.expand_local_calls(imports_by_module)

    # Step 4: Build set of modules that have @dead_code_ignore true
    ignored_modules =
      all_asts
      |> Enum.flat_map(fn {path, data} ->
        source =
          case File.read(path) do
            {:ok, content} -> content
            _ -> ""
          end

        if String.contains?(source, "@dead_code_ignore") do
          Enum.map(data[:modules] || [], fn mod -> mod.name end)
        else
          []
        end
      end)
      |> MapSet.new()

    # Step 4a: Router-declared controller actions. Any function appearing
    # as `get/post/put/patch/delete "path", Controller, :action` or as a
    # `resources` action in any router file is an entry point called by
    # Phoenix at runtime — the static call graph never sees the dispatch.
    # Extract {controller, action_name, arity=2} tuples across the project
    # and exempt them. Same signal `Builder.add_router_dispatch_edges/2`
    # uses for graph edges; exempting here short-circuits the dead_code
    # check without requiring graph traversal.
    router_actions = collect_router_actions(all_asts)

    # Step 4b: Build set of modules that are `defimpl` implementations.
    # Functions inside a defimpl are reached via protocol dispatch at
    # runtime — the static call graph never sees the call site, so
    # without this signal every defimpl function looks dead. `impl_for`
    # is set by the extractor (see `Giulia.AST.Extraction.module_node_info/1`
    # for the defimpl clause). See `feedback_dispatch_edge_synthesis.md`
    # for why this lives here rather than as a per-detector heuristic.
    protocol_impl_modules =
      all_asts
      |> Enum.flat_map(fn {_path, data} -> data[:modules] || [] end)
      |> Enum.filter(fn mod -> is_binary(Map.get(mod, :impl_for)) end)
      |> MapSet.new(& &1.name)

    # Step 4c: Configured dispatch-pattern entry points. Patterns are
    # declared in priv/config/dispatch_patterns.json and cover runtime-
    # dispatched calls the AST walker cannot see: shell-script release
    # overlays (text_match over rel/overlays/*.sh), ExMachina `*_factory`
    # naming-convention dispatch, and any future pattern added to the
    # config. Universal defaults — no per-codebase opt-in.
    dispatch_entries =
      Giulia.Knowledge.DispatchPatterns.entry_points(
        project_path,
        all_asts,
        all_functions
      )

    # Step 4d: Function-reference targets surfaced by Builder Pass 10 —
    # any function vertex that has at least one incoming `{:calls,
    # :mfa_ref | :capture_ref | :apply_ref}` edge from another function.
    # These are runtime-dispatched references through MFA tuples, `&`
    # captures, or `apply/3` calls; without this exemption every PromEx
    # / telemetry / Task.async-MFA / supervisor-child-spec entry would
    # appear dead even though the literal naming the function exists in
    # source. Read directly off the graph; no per-codebase config.
    reference_targets =
      graph
      |> Graph.edges()
      |> Enum.filter(fn edge ->
        match?(
          {:calls, kind}
          when kind in [
                 :mfa_ref,
                 :capture_ref,
                 :apply_ref,
                 :mfa_arg_ref,
                 :use_import_ref
               ],
          edge.label
        )
      end)
      |> Enum.map(fn edge -> edge.v2 end)
      |> MapSet.new()

    # Step 4e: Template-referenced functions (slice-a). Walks every
    # *.heex / *.eex under the project for qualified function refs
    # (`{Mod.fn(...)}`, `&Mod.fn/N`, `<Mod.fn>` component) and local
    # refs (`fn(...)`, `<.fn>`) per file. Local refs are bound to a
    # conventional View module via path conventions (older
    # `templates/<view>/...` → `<View>View`; newer colocated
    # `path/foo.html.heex` → module declared in `path/foo.ex`).
    template_refs = Giulia.Knowledge.TemplateReferences.scan(project_path)

    module_index =
      all_asts
      |> Enum.reduce(%{}, fn {file_path, data}, acc ->
        case data[:modules] || [] do
          [%{name: first} | _] -> Map.put(acc, file_path, first)
          _ -> acc
        end
      end)

    template_locals_per_module =
      template_refs.local_per_file
      |> Enum.reduce(%{}, fn {file_path, fns}, acc ->
        case Giulia.Knowledge.TemplateReferences.conventional_view_module(file_path, module_index) do
          nil -> acc
          mod -> Map.update(acc, mod, fns, &MapSet.union(&1, fns))
        end
      end)
      |> with_imported_template_locals(imports_by_module)

    # Reached without a direct call: generated, ignored, protocol
    # implementation, router action, dispatch pattern, implicit function,
    # behaviour callback (declared, or marked `@impl` in source), function
    # reference, template reference.
    reached_otherwise? = fn func ->
      name_arity = {to_string(func.name), func.arity}

      Map.has_key?(func, :generated) or Map.has_key?(func, :impl) or
        MapSet.member?(ignored_modules, func.module) or
        MapSet.member?(protocol_impl_modules, func.module) or
        MapSet.member?(router_actions, {func.module, to_string(func.name), func.arity}) or
        MapSet.member?(dispatch_entries, {func.module, to_string(func.name), func.arity}) or
        MapSet.member?(Giulia.Config.DispatchInvariants.implicit_functions(), name_arity) or
        MapSet.member?(impl_callbacks, {func.module, to_string(func.name), func.arity}) or
        MapSet.member?(reference_targets, "#{func.module}.#{func.name}/#{func.arity}") or
        MapSet.member?(template_refs.qualified, "#{func.module}.#{func.name}") or
        template_local_match?(template_locals_per_module, func)
    end

    # Step 5: Find dead functions. A call at any arity counts (function
    # entries do not carry their default-argument range).
    dead =
      all_functions
      |> Enum.reject(fn func ->
        reached_otherwise?.(func) or
          MapSet.member?(called_functions, {func.module, to_string(func.name), func.arity}) or
          MapSet.member?(
            called_functions,
            {func.module, :local, to_string(func.name), func.arity}
          ) or
          called_with_any_arity?(called_functions, func) or
          called_by_unresolved_alias?(called_functions, func)
      end)
      |> Enum.map(fn func ->
        %{
          module: func.module,
          name: to_string(func.name),
          arity: func.arity,
          type: func.type,
          file: func.file,
          line: func.line
        }
      end)
      |> Enum.sort_by(&{&1.module, &1.name, &1.arity})

    classifier_signals =
      Giulia.Knowledge.DeadCodeClassifier.compute_signals(project_path, all_asts)

    classified =
      Enum.map(dead, fn entry ->
        Map.put(
          entry,
          :category,
          Giulia.Knowledge.DeadCodeClassifier.classify(entry, classifier_signals)
        )
      end)

    enriched =
      classified
      |> Enum.map(fn e -> Map.put(e, :mfa, "#{e.module}.#{e.name}/#{e.arity}") end)
      |> Giulia.Enrichment.Consumer.attach(project_path)
      |> Giulia.Enrichment.Consumer.apply_response_cap()

    summary = Giulia.Knowledge.DeadCodeClassifier.summarize(enriched)

    # Arity variants are judged per arity: a call reaches an arity only
    # when its own arity falls within that definition's default-argument
    # range. Exposed by `Store.find_dead_code(path, group_by: "mfa")`.
    min_arities = min_arities(all_asts)

    variants =
      all_functions
      |> Enum.map(fn func ->
        %{
          module: func.module,
          name: to_string(func.name),
          arity: func.arity,
          used?:
            reached_otherwise?.(func) or
              called_in_arity_range?(called_functions, func, min_arities) or
              called_by_unresolved_alias?(called_functions, func)
        }
      end)
      |> unused_variants()

    {:ok,
     %{
       dead: enriched,
       count: length(enriched),
       total: length(all_functions),
       summary: summary,
       unused_variants: variants
     }}
  end

  # {module, name, arity} => the lowest arity the definition accepts
  # (default arguments); the arity itself when it has none.
  defp min_arities(all_asts) do
    for {_path, data} <- all_asts,
        func <- data[:functions] || [],
        into: %{} do
      {{Map.get(func, :module), to_string(func.name), func.arity},
       Map.get(func, :min_arity, func.arity)}
    end
  end

  defp called_in_arity_range?(called_functions, func, min_arities) do
    module = func.module
    name = to_string(func.name)
    min = Map.get(min_arities, {module, name, func.arity}, func.arity)

    Enum.any?(called_functions, fn
      {^module, ^name, arity} when is_integer(arity) ->
        arity >= min and arity <= func.arity

      {^module, :local, ^name, arity} when is_integer(arity) ->
        arity >= min and arity <= func.arity

      _ ->
        false
    end)
  end

  # ============================================================================
  # Coupling Score (Function-level)
  # ============================================================================

  @spec coupling(String.t()) :: {:ok, map()}
  def coupling(project_path) do
    all_asts = Giulia.Context.Store.all_asts(project_path)

    # Walk all source files and collect {caller_module, callee_module, function_name} tuples
    call_pairs =
      Enum.reduce(all_asts, [], fn {path, data}, acc ->
        caller_module =
          case data[:modules] do
            [%{name: name} | _] -> name
            _ -> nil
          end

        if caller_module do
          source =
            case File.read(path) do
              {:ok, content} -> content
              _ -> ""
            end

          case Sourceror.parse_string(source) do
            {:ok, ast} ->
              {_ast, calls} =
                Macro.prewalk(ast, acc, fn
                  # Remote call: Module.func(args)
                  {{:., _, [{:__aliases__, _, parts}, func_name]}, _meta, args} = node, list
                  when is_atom(func_name) and is_list(args) ->
                    callee = Enum.map_join(parts, ".", &safe_part_to_string/1)

                    if callee != caller_module do
                      {node, [{caller_module, callee, to_string(func_name)} | list]}
                    else
                      {node, list}
                    end

                  node, list ->
                    {node, list}
                end)

              calls

            _ ->
              acc
          end
        else
          acc
        end
      end)

    # Group by {caller, callee} pair, count calls and distinct functions
    pairs =
      call_pairs
      |> Enum.group_by(fn {caller, callee, _func} -> {caller, callee} end)
      |> Enum.map(fn {{caller, callee}, calls} ->
        functions = calls |> Enum.map(fn {_, _, f} -> f end) |> Enum.uniq() |> Enum.sort()

        %{
          caller: caller,
          callee: callee,
          call_count: length(calls),
          functions: functions,
          distinct_functions: length(functions)
        }
      end)
      |> Enum.sort_by(fn p -> -p.call_count end)
      |> Enum.take(50)

    {:ok, %{pairs: pairs, count: length(pairs)}}
  end

  # ============================================================================
  # Cached Metric Computation (Build 97, expanded Build 99)
  # ============================================================================

  @doc """
  Compute all heavy metrics in one pass: heatmap, change_risk, god_modules,
  dead_code, and coupling.

  Single Sourceror pass via `collect_remote_calls/1` feeds both coupling and
  coupling_map (was two separate parses before Build 99). Called by
  Knowledge.Store in a background Task after graph rebuild, results cached
  for <10ms reads.
  """
  @spec compute_cached_metrics(Graph.t(), String.t()) :: map()
  def compute_cached_metrics(graph, project_path) do
    all_asts = Giulia.Context.Store.all_asts(project_path)

    # Single Sourceror pass for all coupling-derived metrics
    call_triples = collect_remote_calls(all_asts)
    coupling_map = build_coupling_map_from_calls(call_triples)

    heatmap = heatmap_with_coupling(graph, project_path, all_asts, coupling_map)
    change_risk = change_risk_with_coupling(graph, project_path, all_asts, coupling_map)
    god_modules = god_modules_impl(graph, project_path, all_asts)
    dead_code = dead_code_with_asts(graph, project_path, all_asts)
    coupling = coupling_from_calls(call_triples)

    %{
      heatmap: heatmap,
      change_risk: change_risk,
      god_modules: god_modules,
      dead_code: dead_code,
      coupling: coupling
    }
  end

  # ============================================================================
  # Shared Call Collection (Build 99)
  # ============================================================================

  @doc """
  Single Sourceror pass over all ASTs — collects `{caller, callee, func_name}`
  triples for every remote call. Both `coupling_from_calls/1` and
  `build_coupling_map_from_calls/1` derive their output from these triples,
  eliminating the double-parse that existed before Build 99.
  """
  @spec collect_remote_calls(map()) :: [{String.t(), String.t(), String.t()}]
  def collect_remote_calls(all_asts) do
    Enum.reduce(all_asts, [], fn {path, data}, acc ->
      caller_module =
        case data[:modules] do
          [%{name: name} | _] -> name
          _ -> nil
        end

      if caller_module do
        source =
          case File.read(path) do
            {:ok, content} -> content
            _ -> ""
          end

        case Sourceror.parse_string(source) do
          {:ok, ast} ->
            {_ast, calls} =
              Macro.prewalk(ast, acc, fn
                {{:., _, [{:__aliases__, _, parts}, func_name]}, _meta, args} = node, list
                when is_atom(func_name) and is_list(args) ->
                  callee = Enum.map_join(parts, ".", &safe_part_to_string/1)

                  if callee != caller_module do
                    {node, [{caller_module, callee, to_string(func_name)} | list]}
                  else
                    {node, list}
                  end

                node, list ->
                  {node, list}
              end)

            calls

          _ ->
            acc
        end
      else
        acc
      end
    end)
  end

  @doc """
  Derive coupling pairs from pre-collected call triples.
  Same output as `coupling/1` but without re-parsing source files.
  """
  @spec coupling_from_calls([{String.t(), String.t(), String.t()}]) :: {:ok, map()}
  def coupling_from_calls(call_triples) do
    pairs =
      call_triples
      |> Enum.group_by(fn {caller, callee, _func} -> {caller, callee} end)
      |> Enum.map(fn {{caller, callee}, calls} ->
        functions = calls |> Enum.map(fn {_, _, f} -> f end) |> Enum.uniq() |> Enum.sort()

        %{
          caller: caller,
          callee: callee,
          call_count: length(calls),
          functions: functions,
          distinct_functions: length(functions)
        }
      end)
      |> Enum.sort_by(fn p -> -p.call_count end)
      |> Enum.take(50)

    {:ok, %{pairs: pairs, count: length(pairs)}}
  end

  @doc """
  Derive coupling map from pre-collected call triples.
  Same output as `build_coupling_map/1` but without re-parsing source files.
  """
  @spec build_coupling_map_from_calls([{String.t(), String.t(), String.t()}]) :: map()
  def build_coupling_map_from_calls(call_triples) do
    call_triples
    |> Enum.group_by(fn {caller, _callee, _func} -> caller end)
    |> Enum.map(fn {caller, triples} ->
      max_to_one =
        triples
        |> Enum.frequencies_by(fn {_caller, callee, _func} -> callee end)
        |> Map.values()
        |> Enum.max(fn -> 0 end)

      {caller, max_to_one}
    end)
    |> Map.new()
  end

  # --- Private helpers ---

  # Build a map of module -> max coupling count to any single other module
  defp build_coupling_map(all_asts) do
    call_pairs =
      Enum.reduce(all_asts, [], fn {path, data}, acc ->
        caller =
          case data[:modules] do
            [%{name: name} | _] -> name
            _ -> nil
          end

        if caller do
          source =
            case File.read(path) do
              {:ok, content} -> content
              _ -> ""
            end

          case Sourceror.parse_string(source) do
            {:ok, ast} ->
              {_ast, calls} =
                Macro.prewalk(ast, acc, fn
                  {{:., _, [{:__aliases__, _, parts}, func_name]}, _meta, args} = node, list
                  when is_atom(func_name) and is_list(args) ->
                    callee = Enum.map_join(parts, ".", &safe_part_to_string/1)

                    if callee != caller do
                      {node, [{caller, callee} | list]}
                    else
                      {node, list}
                    end

                  node, list ->
                    {node, list}
                end)

              calls

            _ ->
              acc
          end
        else
          acc
        end
      end)

    # For each caller module, find the max call count to any single callee
    call_pairs
    |> Enum.group_by(fn {caller, _callee} -> caller end)
    |> Enum.map(fn {caller, pairs} ->
      max_to_one =
        pairs
        |> Enum.frequencies_by(fn {_caller, callee} -> callee end)
        |> Map.values()
        |> Enum.max(fn -> 0 end)

      {caller, max_to_one}
    end)
    |> Map.new()
  end

  # Walk all source files to collect function calls: remote (Module.func) and local (func).
  #
  # Two bugs previously lived here, both the same "first module wins"
  # class the Builder refactor closed elsewhere (commit 7792107):
  #
  # 1. Files with multiple top-level `defmodule` blocks attributed every
  #    local call to the FIRST module. A file with `defmodule MyApp.Utils.
  #    ErrorTag`, `defmodule MyApp.Utils.Interface`, and `defmodule
  #    MyApp.Utils` in that order would tag every `defp call/5` caller
  #    inside `MyApp.Utils` under the first module (`ErrorTag`) — dead_code
  #    then looked up `{MyApp.Utils, :local, call, 5}` and missed, flagging
  #    the function as dead despite obvious same-module callers.
  # 2. Multi-segment aliases weren't resolved. `alias MyApp.Ingestion`
  #    in a caller lets it reference `Ingestion.Request.build(...)`; the
  #    old code stored that as `{"Ingestion.Request", "build", 1}` because
  #    the alias map only indexed single-segment short names. dead_code's
  #    full-qualified lookup (`{"MyApp.Ingestion.Request", ...}`) missed.
  #
  # Fix for (1): `Macro.traverse/4` with an enclosing-module stack, same
  # pattern as `Giulia.AST.Extraction.extract_functions/1`. Fix for (2):
  # resolve the first segment of `parts` through the alias map, then
  # prepend the resolved full name to the remaining segments.
  @local_call_exclusions [
    :def,
    :defp,
    :defmodule,
    :defmacro,
    :defmacrop,
    :defdelegate,
    :defguard,
    :defguardp,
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
  ]

  @doc false
  def collect_all_calls(all_asts) do
    Enum.reduce(all_asts, MapSet.new(), fn {path, data}, acc ->
      # Build alias map: "Schema" → "Realm.Compute.Schema". `as:` names
      # the short form (`alias A.Store, as: KStore`, `require A.B, as: C`).
      alias_map =
        (data[:imports] || [])
        |> Enum.flat_map(&alias_entry/1)
        |> Map.new()

      # Read source from disk — ETS stores metadata, not raw source.
      source =
        case File.read(path) do
          {:ok, content} -> content
          _ -> ""
        end

      case Sourceror.parse_string(source) do
        {:ok, ast} ->
          fallback_module =
            case data[:modules] do
              [%{name: name} | _] -> name
              _ -> "Unknown"
            end

          {_ast, {calls, _stack}} =
            Macro.traverse(
              ast,
              {acc, []},
              fn node, state -> call_traverse_pre(node, state, alias_map, fallback_module) end,
              &call_traverse_post/2
            )

          calls

        _ ->
          acc
      end
    end)
  end

  defp alias_entry(%{type: type, as: "unresolved"}) when type in [:alias, :require], do: []

  defp alias_entry(%{type: type, module: module, as: short}) when type in [:alias, :require],
    do: [{short, module}]

  defp alias_entry(%{type: :alias, module: module}),
    do: [{module |> String.split(".") |> List.last(), module}]

  defp alias_entry(_directive), do: []

  defp call_traverse_pre(node, {set, stack}, alias_map, fallback_module) do
    case safe_module_local_name(node) do
      {:ok, local_name} ->
        full_name = join_name(stack, local_name)
        {node, {set, [full_name | stack]}}

      :skip ->
        current_module = List.first(stack) || fallback_module

        case inline_template(node) do
          {:ok, source} ->
            {node, {template_calls(set, source, alias_map, current_module), stack}}

          :none ->
            set = add_framework_reference(set, node, alias_map, current_module)
            node = strip_non_calls(node)

            case classify_call(node, alias_map, current_module) do
              {:ok, entry} -> {node, {MapSet.put(set, entry), stack}}
              :skip -> {node, {set, stack}}
            end
        end
    end
  end

  # Functions the compiler or a framework calls because the source names
  # them, not because the source calls them: a function plug
  # (`plug :name` calls name/2 with the conn and the options), the
  # `__using__/1` of a `use`d module and the `__before_compile__/1` of an
  # `@before_compile` module.
  defp add_framework_reference(set, {:plug, _, [name | _]}, _alias_map, current_module) do
    case literal(name) do
      atom when is_atom(atom) and not is_nil(atom) and not is_boolean(atom) ->
        MapSet.put(set, {current_module, :local, Atom.to_string(atom), 2})

      _ ->
        set
    end
  end

  defp add_framework_reference(set, {:use, _, [target | _]}, alias_map, current_module),
    do: put_callback(set, target, "__using__", alias_map, current_module)

  defp add_framework_reference(
         set,
         {:@, _, [{:before_compile, _, [target]}]},
         alias_map,
         current_module
       ),
       do: put_callback(set, target, "__before_compile__", alias_map, current_module)

  defp add_framework_reference(set, _node, _alias_map, _current_module), do: set

  defp put_callback(set, {:__MODULE__, _, _}, name, _alias_map, current_module),
    do: MapSet.put(set, {current_module, name, 1})

  defp put_callback(set, {:__aliases__, _, parts}, name, alias_map, _current_module),
    do: MapSet.put(set, {resolve_alias(parts, alias_map), name, 1})

  defp put_callback(set, _target, _name, _alias_map, _current_module), do: set

  # An inline HEEx template (`~H`): its content is a string to the parser,
  # so the calls in it (`{helper(@x)}`, `<.component>`,
  # `<Alias.component>`) were never seen.
  defp inline_template({:sigil_H, _, [{:<<>>, _, parts}, _modifiers]}) when is_list(parts) do
    {:ok, parts |> Enum.filter(&is_binary/1) |> Enum.join()}
  end

  defp inline_template(_node), do: :none

  # The template's calls, resolved in the scope of the module that holds
  # it. A component receives its assigns: `name/1`.
  defp template_calls(set, source, alias_map, current_module) do
    %{expressions: expressions, components: components} =
      Giulia.Knowledge.TemplateReferences.template_parts(source)

    set =
      Enum.reduce(components, set, fn
        {nil, name}, acc ->
          MapSet.put(acc, {current_module, :local, name, 1})

        {module, name}, acc ->
          MapSet.put(acc, {resolve_alias(String.split(module, "."), alias_map), name, 1})
      end)

    Enum.reduce(expressions, set, &expression_calls(&2, &1, alias_map, current_module))
  end

  # An expression that does not parse on its own (a fragment the
  # template scanner cut badly) names nothing.
  defp expression_calls(set, expression, alias_map, current_module) do
    case Code.string_to_quoted(expression) do
      {:ok, ast} ->
        {_ast, set} =
          Macro.prewalk(ast, set, fn node, acc ->
            node = strip_non_calls(node)

            case classify_call(node, alias_map, current_module) do
              {:ok, entry} -> {node, MapSet.put(acc, entry)}
              :skip -> {node, acc}
            end
          end)

        set

      {:error, _} ->
        set
    end
  end

  @definition_kinds [:def, :defp, :defmacro, :defmacrop, :defguard, :defguardp, :defdelegate]
  @typespec_attributes [:spec, :callback, :macrocallback, :type, :typep, :opaque]

  # A definition head `name(args)` and a typespec `name(types)` have the
  # shape of a local call. Walked as-is, every function with arguments
  # "called" itself through its own head and @spec, so dead-code detection
  # could only ever report zero-arity functions. Drop the head (keeping
  # guards and default-argument values, which do contain calls) and the
  # typespec body; the traversal then descends into what remains.
  # `defdelegate name(args), to: Mod, as: other` defines name/n here and
  # calls Mod.other/n: walk it as that remote call.
  defp strip_non_calls({:defdelegate, meta, [head, opts]}) when is_list(opts) do
    with {name, _, args} when is_atom(name) and is_list(args) <- delegate_head(head),
         {:__aliases__, _, _} = target <- keyword_value(opts, :to) do
      target_name = literal(keyword_value(opts, :as)) || name
      {:defdelegate, meta, [{{:., meta, [target, target_name]}, meta, args}]}
    else
      _ -> {:defdelegate, meta, []}
    end
  end

  # A local capture `&name/arity` names name/arity without an argument list,
  # so it never looked like a call: walk it as one.
  defp strip_non_calls({:&, meta, [{:/, _, [{name, _, ctx}, arity]}]})
       when is_atom(name) and is_atom(ctx) do
    case literal(arity) do
      n when is_integer(n) and n >= 0 -> {name, meta, List.duplicate(:_, n)}
      _ -> {:&, meta, []}
    end
  end

  # `value |> f(a)` calls f/2: the piped value is the first argument. Walked
  # as written, the call on the right counted one argument short.
  defp strip_non_calls({:|>, meta, [left, right]}), do: {:|>, meta, [left, piped_call(right)]}

  defp strip_non_calls({kind, meta, [head | rest]}) when kind in @definition_kinds do
    {kind, meta, head_calls(head) ++ rest}
  end

  defp strip_non_calls({:@, meta, [{attr, _, _}]}) when attr in @typespec_attributes do
    {:@, meta, []}
  end

  defp strip_non_calls(node), do: node

  defp piped_call({{:., _, _} = target, meta, args}) when is_list(args),
    do: {target, meta, [:__piped__ | args]}

  defp piped_call({name, meta, args}) when is_atom(name) and is_list(args),
    do: {name, meta, [:__piped__ | args]}

  # `value |> f` without parentheses.
  defp piped_call({name, meta, ctx}) when is_atom(name) and is_atom(ctx),
    do: {name, meta, [:__piped__]}

  defp piped_call(other), do: other

  defp head_calls({:when, _, [head | guards]}), do: head_calls(head) ++ guards

  defp head_calls({_name, _, args}) when is_list(args) do
    for {:\\, _, [_pattern, default]} <- args, do: default
  end

  defp head_calls(_head), do: []

  defp delegate_head({:when, _, [head | _]}), do: head
  defp delegate_head(head), do: head

  # Sourceror wraps literals (keyword keys, integers, atoms) in __block__.
  defp keyword_value(opts, key) do
    Enum.find_value(opts, fn {k, v} -> if literal(k) == key, do: v end)
  end

  defp literal({:__block__, _, [value]}), do: value
  defp literal(value) when is_atom(value) or is_integer(value), do: value
  defp literal(_), do: nil

  defp call_traverse_post(node, {set, stack}) do
    case safe_module_local_name(node) do
      {:ok, _} ->
        case stack do
          [_ | rest] -> {node, {set, rest}}
          [] -> {node, {set, []}}
        end

      :skip ->
        {node, {set, stack}}
    end
  end

  # Narrow-scope detector of the same module-producing nodes
  # `Extraction.module_node_info/1` handles. Kept local here rather than
  # duplicating the full return-shape — we only need the local name.
  defp safe_module_local_name({:defmodule, _meta, [{:__aliases__, _, parts} | _]})
       when is_list(parts) do
    {:ok, parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")}
  end

  defp safe_module_local_name({:defmodule, _meta, [atom_name | _]}) when is_atom(atom_name) do
    {:ok, Atom.to_string(atom_name)}
  end

  defp safe_module_local_name({:defprotocol, _meta, [{:__aliases__, _, parts} | _]})
       when is_list(parts) do
    {:ok, parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")}
  end

  defp safe_module_local_name(
         {:defimpl, _meta, [{:__aliases__, _, proto_parts}, [{for_key, type_ast}] | _]}
       )
       when is_list(proto_parts) do
    if for_key == :for or match?({:__block__, _, [:for]}, for_key) do
      proto = proto_parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")

      case type_ast_parts(type_ast) do
        {:ok, type_name} -> {:ok, "#{proto}.#{type_name}"}
        :skip -> :skip
      end
    else
      :skip
    end
  end

  defp safe_module_local_name(_), do: :skip

  defp type_ast_parts({:__aliases__, _, parts}) when is_list(parts),
    do: {:ok, parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")}

  defp type_ast_parts({:__block__, _, [{:__aliases__, _, parts}]}) when is_list(parts),
    do: {:ok, parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")}

  defp type_ast_parts(atom) when is_atom(atom), do: {:ok, Atom.to_string(atom)}

  defp type_ast_parts({:__block__, _, [atom]}) when is_atom(atom),
    do: {:ok, Atom.to_string(atom)}

  defp type_ast_parts(_), do: :skip

  defp join_name([], local), do: local
  defp join_name([top | _], local), do: "#{top}.#{local}"

  # Classify a non-module node as a remote call / local call / skip.
  defp classify_call(
         {{:., _, [{:__aliases__, _, parts}, func_name]}, _meta, args},
         alias_map,
         _current_module
       )
       when is_atom(func_name) and is_list(args) do
    {:ok, {resolve_alias(parts, alias_map), to_string(func_name), length(args)}}
  end

  defp classify_call(
         {{:., _, [mod_atom, func_name]}, _meta, args},
         _alias_map,
         _current_module
       )
       when is_atom(mod_atom) and is_atom(func_name) and is_list(args) do
    mod = String.replace_leading(Atom.to_string(mod_atom), "Elixir.", "")
    {:ok, {mod, to_string(func_name), length(args)}}
  end

  defp classify_call({func_name, _meta, args}, _alias_map, current_module)
       when is_atom(func_name) and is_list(args) and func_name not in @local_call_exclusions do
    {:ok, {current_module, :local, to_string(func_name), length(args)}}
  end

  defp classify_call(_node, _alias_map, _current_module), do: :skip

  # Resolve a multi-segment alias reference. `alias MyApp.Ingestion`
  # makes `Ingestion.Request` mean `MyApp.Ingestion.Request` — the
  # old code only indexed single-segment short names, so multi-segment
  # references fell through and landed in the call-set under the
  # unresolved short form.
  defp resolve_alias(parts, alias_map) do
    raw_segments = Enum.map(parts, &safe_part_to_string/1)

    case raw_segments do
      [first | rest] ->
        case Map.get(alias_map, first) do
          nil -> Enum.join(raw_segments, ".")
          full -> Enum.join([full | rest], ".")
        end

      [] ->
        ""
    end
  end

  # Check if a function is called with any arity (handles default arguments)
  defp called_with_any_arity?(called_functions, func) do
    mod = func.module
    name = to_string(func.name)

    Enum.any?(called_functions, fn
      {^mod, ^name, _any_arity} -> true
      {^mod, :local, ^name, _any_arity} -> true
      _ -> false
    end)
  end

  # Suffix-match fallback for calls made through macro-injected aliases.
  # Why: When a file uses e.g. `use MyAppWeb, :view` whose __using__/1
  # expands to inject `alias MyAppWeb.Schemas`, that injected alias is
  # invisible to Giulia's static import extraction. A subsequent
  # `alias Schemas.Goal.CustomProps` then resolves through the file's
  # alias table to the short form `Schemas.Goal.CustomProps` — which
  # never matches the real module `MyAppWeb.Schemas.Goal.CustomProps`.
  # This helper counts a function as called when some recorded target
  # is a dot-bounded suffix of its module — i.e., the caller used a
  # short name that matches the tail of the full name. General across
  # any Elixir codebase using the `use Foo, :shape` meta-macro idiom
  # (Phoenix, Absinthe, user code). Trade-off: can over-exempt when
  # two modules share a dot-bounded suffix and the same {name, arity};
  # rare in practice and dead_code false negatives are less painful
  # than false positives (users don't waste triage time on non-issues).
  @doc false
  def called_by_unresolved_alias?(called_functions, func) do
    name_str = to_string(func.name)
    arity = func.arity
    full_mod = func.module

    Enum.any?(called_functions, fn
      {recorded_mod, ^name_str, ^arity} when is_binary(recorded_mod) ->
        recorded_mod != full_mod and
          String.ends_with?(full_mod, "." <> recorded_mod)

      _ ->
        false
    end)
  end

  defp safe_part_to_string(part) when is_atom(part), do: Atom.to_string(part)
  defp safe_part_to_string(part) when is_binary(part), do: part
  defp safe_part_to_string({:__MODULE__, _, _}), do: "__MODULE__"
  defp safe_part_to_string({atom, _, _}) when is_atom(atom), do: Atom.to_string(atom)
  defp safe_part_to_string(other), do: inspect(other)

  # ============================================================================
  # Router action collection
  # ============================================================================

  @resources_default_actions [:index, :show, :new, :create, :edit, :update, :delete]

  @doc false
  def collect_router_actions(all_asts) do
    Enum.reduce(all_asts, MapSet.new(), fn {path, data}, acc ->
      alias_map =
        (data[:imports] || [])
        |> Enum.filter(fn imp -> imp.type == :alias end)
        |> Map.new(fn imp ->
          short = imp.module |> String.split(".") |> List.last()
          {short, imp.module}
        end)

      case File.read(path) do
        {:ok, source} ->
          case Sourceror.parse_string(source) do
            {:ok, ast} ->
              routes = walk_routes_with_scope(ast, alias_map)

              Enum.reduce(routes, acc, fn {mod, name, arity}, set ->
                MapSet.put(set, {mod, name, arity})
              end)

            _ ->
              acc
          end

        _ ->
          acc
      end
    end)
  end

  # Scope-aware router walk — matches Builder Pass 9's traversal so
  # dead_code's exemption MapSet and the graph edges see exactly the
  # same controller actions.
  defp walk_routes_with_scope(ast, alias_map) do
    {_ast, {routes, _stack}} =
      Macro.traverse(
        ast,
        {[], []},
        fn node, {acc, stack} = state ->
          case scope_namespace_for_exemption(node) do
            {:ok, ns} ->
              {node, {acc, [ns | stack]}}

            :skip ->
              case route_call_for_exemption(node, alias_map, List.first(stack)) do
                {:ok, rs} -> {node, {rs ++ acc, stack}}
                :skip -> {node, state}
              end
          end
        end,
        fn node, {acc, stack} ->
          case scope_namespace_for_exemption(node) do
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

  defp scope_namespace_for_exemption({:scope, _meta, args}) when is_list(args) do
    aliased =
      Enum.find(args, fn
        {:__aliases__, _, _} -> true
        _ -> false
      end)

    cond do
      aliased != nil ->
        {:__aliases__, _, parts} = aliased
        {:ok, parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")}

      true ->
        found =
          Enum.find_value(args, fn
            opts when is_list(opts) ->
              case Keyword.get(opts, :alias) do
                {:__aliases__, _, parts} ->
                  parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")

                atom when is_atom(atom) and not is_nil(atom) ->
                  Atom.to_string(atom)

                _ ->
                  nil
              end

            _ ->
              nil
          end)

        {:ok, found}
    end
  end

  defp scope_namespace_for_exemption(_), do: :skip

  defp route_call_for_exemption(
         {verb, _meta, [_path, {:__aliases__, _, parts}, action | _rest]},
         alias_map,
         scope_ns
       )
       when is_atom(verb) and is_atom(action) do
    if Giulia.Config.DispatchInvariants.router_verb?(verb) do
      controller = resolve_controller_name(parts, alias_map, scope_ns)
      {:ok, [{controller, to_string(action), 2}]}
    else
      :skip
    end
  end

  defp route_call_for_exemption(
         {verb, _meta, [_path, {:__aliases__, _, parts}, {:__block__, _, [action]} | _rest]},
         alias_map,
         scope_ns
       )
       when is_atom(verb) and is_atom(action) do
    if Giulia.Config.DispatchInvariants.router_verb?(verb) do
      controller = resolve_controller_name(parts, alias_map, scope_ns)
      {:ok, [{controller, to_string(action), 2}]}
    else
      :skip
    end
  end

  defp route_call_for_exemption(
         {:resources, _meta, [_path, {:__aliases__, _, parts}]},
         alias_map,
         scope_ns
       ) do
    controller = resolve_controller_name(parts, alias_map, scope_ns)
    {:ok, Enum.map(@resources_default_actions, fn a -> {controller, to_string(a), 2} end)}
  end

  defp route_call_for_exemption(
         {:resources, _meta, [_path, {:__aliases__, _, parts}, opts]},
         alias_map,
         scope_ns
       )
       when is_list(opts) do
    controller = resolve_controller_name(parts, alias_map, scope_ns)
    actions = resources_actions_from_opts(opts)
    {:ok, Enum.map(actions, fn a -> {controller, to_string(a), 2} end)}
  end

  defp route_call_for_exemption(_node, _alias_map, _scope_ns), do: :skip

  defp resolve_controller_name(parts, alias_map, scope_ns) do
    raw = parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")

    with_scope =
      if scope_ns in [nil, ""] do
        raw
      else
        "#{scope_ns}.#{raw}"
      end

    resolve_alias_prefix_for_parts(with_scope, alias_map)
  end

  defp resolve_alias_prefix_for_parts(raw, alias_map) do
    case String.split(raw, ".", parts: 2) do
      [first] ->
        Map.get(alias_map, first, raw)

      [first, rest] ->
        case Map.get(alias_map, first) do
          nil -> raw
          full -> "#{full}.#{rest}"
        end
    end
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

  # template_locals_per_module maps "Mod" → MapSet of fn-name strings
  # called locally in any template bound to that module via path
  # convention. A dead-code candidate matches when its module appears
  # as a key AND its name is in the module's local-fn set.
  # A local name in a template bound to `module` may be a function of a
  # module it imports (`<.flash_group>` in a layout importing
  # CoreComponents): the name counts there too.
  defp with_imported_template_locals(locals_per_module, imports_by_module) do
    Enum.reduce(locals_per_module, locals_per_module, fn {module, names}, acc ->
      imports = Map.get(imports_by_module, module, [])

      for name <- names,
          provider <- Giulia.Knowledge.ModuleImports.providers(imports, name),
          reduce: acc do
        acc -> Map.update(acc, provider, MapSet.new([name]), &MapSet.put(&1, name))
      end
    end)
  end

  defp template_local_match?(template_locals_per_module, func) do
    case Map.fetch(template_locals_per_module, func.module) do
      {:ok, fns} -> MapSet.member?(fns, to_string(func.name))
      :error -> false
    end
  end
end
