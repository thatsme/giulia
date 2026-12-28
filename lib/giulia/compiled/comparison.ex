defmodule Giulia.Compiled.Comparison do
  @moduledoc """
  Compares the graph with the one its call records give, without changing it.

  Temporary: it measures the criteria of `docs/plans/compiled-call-records.md`
  and is removed when the records replace the source passes, or with them when
  the approach is abandoned. `@limit_build` is the build it may not outlive.

  Every difference is assigned to a rule. A rule cites the specification it
  follows from (`rules/0`) and checks the difference against the source or the
  records; what no rule covers is counted as unexplained.

  An added edge that no resolved call supports is not explained by the rule that
  derived it. Such edges are counted apart, as `inferred`, per rule; an edge
  several rules derive is counted under all their names, joined by `+`.

    * `functions` - edges into a function, after the arities default
      arguments generate are folded into the function written in source;
    * `modules` - pairs of modules with any edge between them;
    * `dead_code` - the functions either side reports. Counted apart are those
      only tests call, those a script or service definition names (`named_in`),
      the start functions of modules nothing was found to start (`not_started`),
      and those whose name occurs only as an atom (`not_determined`).
      `kept_by_inferred` are the functions that only inferred edges keep out of
      all these.
    * `callback_check` - the callback edges the loaded modules do not confirm
      (`Giulia.Compiled.CallbackCheck`).

  Only code compiled for the environments of the records is compared. Edges
  out of test files are not: `.exs` files leave no compiled module.
  """

  alias Giulia.AST.SourceTree
  alias Giulia.Compiled.{CallbackCheck, Edges, Records}
  alias Giulia.Knowledge.{DispatchPatterns, Metrics, ModuleImports}

  @limit_build 320

  # Evidence derived from a literal, a behaviour or a convention, where the
  # compiler resolved no call.
  @inferred [
    :callback,
    :child_spec,
    :started,
    :mfa,
    :mfa_prepended,
    :mf,
    :route,
    :layout,
    :view_render,
    :render_errors,
    :logger_handler,
    :plug_init,
    :use_atom
  ]

  @rules %{
    quoted_code:
      "Kernel.SpecialForms.quote/2: a quote's body runs in the module that receives it",
    declared_by_another_module:
      "Module, @behaviour: a behaviour belongs to the module that declares it",
    not_a_callback: "Protocol: dispatch reaches the functions of the protocol only",
    unused_private: "Elixir compiler: an unused private function is not compiled",
    first_module_of_file: "Module: an alias, import or call belongs to the module it stands in",
    alias_prefix: "Kernel.SpecialForms.alias/2: in alias A.{B, C}, A is a prefix and not used",
    other_module: "Kernel.SpecialForms.alias/2: the short name stands for another module here",
    generated_module: "Module.create/3: a module made while compiling has no source of its own",
    named_in_source: "Code, compilation tracers: the compiler resolved a call the file names",
    named_in_template: "Phoenix.Component.embed_templates/2: a template is a function",
    macro_expansion: "Kernel.SpecialForms.quote/2: the call was made where a macro is expanded",
    callback: "Module, @callback: the behaviour calls the functions it declares",
    child_spec: "Supervisor: a child given as Mod or {Mod, arg} has child_spec/1 called",
    started: "Supervisor: the child_spec/1 of a child given to a supervisor names its start",
    mfa: "Kernel.apply/3 and Supervisor.child_spec/0: {module, function, args}",
    mfa_prepended: "Plug.Parsers, :body_reader: the holder puts its arguments before args",
    mf: "Phoenix.Router and Phoenix.Component: generated code names {module, function}",
    route: "Phoenix.Router, Plug.Router.forward/2: a controller action, or a plug's call/2",
    layout: "Phoenix.Controller.put_layout/2: {module, function} is a layout",
    view_render: "Phoenix.Controller.render/3: the view's function named by the template",
    render_errors: "Phoenix.Endpoint, :render_errors: render/2 of the view",
    logger_handler: "Erlang logger_handler: callbacks of the module added as handler",
    plug_init: "Plug: init/1 is called with the options of the plug",
    use_atom: "Kernel.use/2: __using__/1 is called with the name, and applies it",
    calls_itself: "Kernel.def/2: a function reached only from itself is not reached",
    name_of_another:
      "Code, compilation tracers: calls of that name were resolved to other functions",
    not_named: "Kernel.apply/3: nothing in the project's code names the function"
  }

  @doc "The specification each rule follows from."
  @spec rules() :: %{atom() => String.t()}
  def rules, do: @rules

  @doc "The build from which this comparison may no longer exist."
  @spec limit_build() :: pos_integer()
  def limit_build, do: @limit_build

  @doc """
  Compare the graph of `project_path` with its records.

  Counts only, so that the result of a private project can be shared;
  `names: true` adds the differences themselves. The project is also compiled
  for `MIX_ENV=dev`, once per change, and both environments are joined, unless
  `dev: false`. Without dev, code only dev compiles looks unused; the result
  names the environment as missing, with the reason.
  """
  @spec run(String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def run(project_path, opts \\ []) do
    with {:ok, test} <- test_records(project_path) do
      {dev, missing} =
        if Keyword.get(opts, :dev, true),
          do: dev_records(project_path),
          else: {[], %{"dev" => "not requested"}}

      graph = Giulia.Knowledge.Store.graph(project_path)
      asts = Giulia.Context.Store.all_asts(project_path)
      result = compare(project_path, graph, asts, [{"test", test} | dev], opts)
      {:ok, Map.put(result, :environments_missing, missing)}
    end
  end

  defp test_records(project_path) do
    case Records.load(Giulia.Context.Indexer.giulia_build_path(project_path)) do
      {:ok, records} ->
        {:ok, records}

      {:error, reason} ->
        {:error, "no call records for #{project_path} (#{reason}): scan the project first"}
    end
  end

  defp dev_records(project_path) do
    with {:ok, build} <- Giulia.Context.Indexer.compile_for_dev(project_path),
         {:ok, records} <- Records.load(build) do
      {[{"dev", records}], %{}}
    else
      _failed -> {[], %{"dev" => "did not compile"}}
    end
  end

  @doc false
  @spec compare(String.t(), Graph.t(), map(), [{String.t(), Records.t()}], keyword()) :: map()
  def compare(project_path, graph, asts, environments, opts) do
    asts = SourceTree.attach(asts)
    ctx = context(project_path, asts, environments)
    derived = derive(project_path, asts, environments, ctx)

    sections = %{
      functions: compare_functions(graph, derived, ctx),
      modules: compare_modules(graph, derived, ctx),
      dead_code: compare_dead_code(graph, project_path, derived, ctx),
      callback_check: check_callbacks(environments, derived, ctx)
    }

    %{
      environments: Enum.map(environments, &elem(&1, 0)),
      functions_compared: MapSet.size(ctx.functions),
      files_compared: MapSet.size(ctx.files),
      unreadable_modules: environments |> Enum.map(&length(elem(&1, 1).unreadable)) |> Enum.sum(),
      unknown_behaviours: length(derived.unknown),
      rules: used_rules(sections)
    }
    |> Map.merge(if opts[:names], do: sections, else: count(sections))
  end

  # ---------------------------------------------------------------------------
  # What both sides are compared on
  # ---------------------------------------------------------------------------

  defp context(project_path, asts, environments) do
    records = Enum.map(environments, &elem(&1, 1))
    files = for %{files: files} <- records, {file, _} <- files, into: MapSet.new(), do: file

    entries =
      project_path
      |> Giulia.Context.Store.Query.list_functions(nil)
      |> Enum.filter(&MapSet.member?(files, &1.file))

    modules = for %{files: files} <- records, {_, %{modules: ms}} <- files, m <- ms, do: m
    fold = Edges.context(modules, entries)
    events = Enum.flat_map(records, fn %{files: files} -> Enum.flat_map(files, &events/1) end)
    templates = templates(project_path)

    %{
      project_path: project_path,
      asts: asts,
      files: files,
      entries: entries,
      fold: fold,
      modules: Enum.group_by(modules, & &1.module),
      functions: MapSet.new(entries, &Edges.vertex({&1.module, &1.name, &1.arity})),
      file_of: Map.new(entries, &{&1.module, &1.file}) |> Map.merge(module_files(modules)),
      events: events,
      macro_lines: macro_lines(events),
      call_lines: call_lines(events, modules, fold),
      names: Map.new(asts, fn {file, data} -> {file, file_names(file, data)} end),
      scripts: scripts(project_path),
      last_segments: Enum.frequencies_by(module_names(asts), &last_segment/1),
      # What the present detector takes for used by a configured pattern.
      entry_points: DispatchPatterns.entry_points(project_path, asts, entries),
      templates: templates,
      template_names: templates |> Enum.flat_map(&template_names/1) |> MapSet.new()
    }
  end

  defp module_names(asts) do
    for {_file, data} <- asts, %{name: name} <- data[:modules] || [], uniq: true, do: name
  end

  defp last_segment(module), do: module |> String.split(".") |> List.last()

  defp events({_file, %{events: events}}), do: events
  defp module_files(modules), do: Map.new(modules, &{&1.module, &1.source})

  @macros [:remote_macro, :imported_macro, :local_macro]

  defp macro_lines(events) do
    for {kind, _m, _f, _a, caller, _function, line} <- events,
        kind in @macros and line != nil,
        into: MapSet.new(),
        do: {inspect(caller), line}
  end

  # The lines of the resolved calls behind an edge, and behind a pair of modules.
  defp call_lines(events, modules, fold) do
    traced =
      for {_kind, m, f, a, caller, function, line} <- events do
        {name, arity} = function || {"", 0}
        to = f && Edges.fold({inspect(m), to_string(f), a}, fold)
        {{inspect(caller), to_string(name), arity}, inspect(m), to, line}
      end

    compiled =
      for %{refs: refs} <- modules, {:call, from, {m, _, _} = to, line} <- refs do
        {from, m, Edges.fold(to, fold), line}
      end

    (traced ++ compiled)
    |> Enum.flat_map(fn {{caller, _, _} = from, module, to, line} ->
      from = if from = Edges.fold(from, fold), do: Edges.vertex(from), else: caller
      function = if to, do: [{{from, Edges.vertex(to)}, line}], else: []
      [{{caller, module}, line} | function]
    end)
    |> Enum.uniq()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp derive(project_path, asts, environments, ctx) do
    opts = [uses: uses(asts), error_views: error_views(project_path)]

    results =
      Enum.map(environments, fn {_env, records} -> Edges.build(records, ctx.entries, opts) end)

    %{
      edges: results |> Enum.map(& &1.edges) |> Enum.reduce(MapSet.new(), &MapSet.union/2),
      per_environment: Enum.map(results, & &1.edges),
      unstarted:
        results |> Enum.map(& &1.unstarted) |> Enum.reduce(MapSet.new(), &MapSet.union/2),
      unknown: results |> Enum.flat_map(& &1.unknown_behaviours) |> Enum.uniq()
    }
  end

  defp uses(asts) do
    for {_file, %{modules: [%{name: user} | _]} = data} <- asts,
        %{type: :use, module: module, opts: ":" <> name} <- data[:imports] || [],
        do: {user, module, name}
  end

  defp error_views(project_path) do
    for file <- Path.wildcard(Path.join(project_path, "config/*.exs")),
        [_, module] <- Regex.scan(~r/\b(?:html|json):\s*([A-Z][\w.]*)/, File.read!(file)),
        uniq: true,
        do: module
  end

  # ---------------------------------------------------------------------------
  # Edges into functions
  # ---------------------------------------------------------------------------

  defp compare_functions(graph, derived, ctx) do
    today =
      for %{v1: from, v2: to, label: label} <- Graph.edges(graph),
          is_binary(from) and is_binary(to),
          to = fold(to, ctx),
          MapSet.member?(ctx.functions, to),
          from = fold(from, ctx),
          from != to and compared_source?(from, ctx),
          do: {{from, to}, label}

    records = for {from, to, evidence} <- derived.edges, do: {{from, to}, evidence}
    difference(today, records, &missing_rule(&1, &2, ctx), &added_rule(&1, &2, ctx))
  end

  # A module without a file is a behaviour or protocol of a dependency.
  defp compared_source?(from, ctx) do
    MapSet.member?(ctx.functions, from) or is_map_key(ctx.modules, from) or
      (not String.contains?(from, "/") and not defined_module?(from, ctx))
  end

  defp defined_module?(module, ctx) do
    Enum.any?(ctx.asts, fn {_file, data} ->
      Enum.any?(data[:modules] || [], &(&1.name == module))
    end)
  end

  defp fold(vertex, ctx) do
    with [_, module, name, arity] <- Regex.run(~r/^(.+)\.([^.\/]+)\/(\d+)$/, vertex),
         {_, _, _} = mfa <- Edges.fold({module, name, String.to_integer(arity)}, ctx.fold) do
      Edges.vertex(mfa)
    else
      _module_or_unknown -> vertex
    end
  end

  defp difference(today, records, missing_rule, added_rule) do
    today_pairs = Enum.group_by(today, &elem(&1, 0), &elem(&1, 1))
    record_pairs = Enum.group_by(records, &elem(&1, 0), &elem(&1, 1))

    {inferred, resolved} =
      record_pairs |> Map.drop(Map.keys(today_pairs)) |> Map.split_with(&inferred?(elem(&1, 1)))

    %{
      today: map_size(today_pairs),
      records: map_size(record_pairs),
      missing: assign(Map.drop(today_pairs, Map.keys(record_pairs)), missing_rule),
      added: assign(resolved, added_rule),
      inferred: assign(inferred, fn _pair, evidence -> rule_names(evidence) end)
    }
  end

  defp inferred?(evidence), do: Enum.all?(evidence, &(&1 in @inferred))
  defp rule_names(evidence), do: evidence |> Enum.uniq() |> Enum.sort() |> Enum.join("+")

  defp assign(pairs, rule) do
    Enum.group_by(
      pairs,
      fn {pair, labels} -> rule.(pair, labels) || :unexplained end,
      fn {{from, to}, labels} -> %{from: from, to: to, labels: Enum.map(labels, &inspect/1)} end
    )
  end

  defp missing_rule({from, to}, labels, ctx) do
    cond do
      not compiled?(to, ctx) or (String.contains?(from, "/") and not compiled?(from, ctx)) ->
        :unused_private

      Enum.any?(labels, &match?({:calls, :behaviour_impl}, &1)) and not declares?(to, from, ctx) ->
        :declared_by_another_module

      Enum.any?(labels, &match?({:calls, :protocol_impl}, &1)) ->
        :not_a_callback

      quoted?(from, to, ctx) ->
        :quoted_code

      true ->
        nil
    end
  end

  # Private functions only: a public one is always compiled.
  defp compiled?(vertex, ctx) do
    module = module(vertex)
    mfa = split(vertex)

    ctx.modules |> Map.get(module, []) |> Enum.any?(&(mfa in &1.functions)) or
      not Enum.any?(ctx.entries, fn f ->
        f.type == :defp and Edges.vertex({f.module, f.name, f.arity}) == vertex
      end)
  end

  defp declares?(function, behaviour, ctx) do
    ctx.modules
    |> Map.get(module(function), [])
    |> Enum.any?(fn info -> behaviour in Enum.map(info.behaviours, &inspect/1) end)
  end

  # The call stands in a `quote` of the caller's file, and the compiler saw it
  # made by another module.
  defp quoted?(from, to, ctx) do
    {module, name, arity} = split(to)

    called_elsewhere? =
      Enum.any?(ctx.events, fn {_kind, m, f, a, caller, _function, _line} ->
        f != nil and to_string(f) == name and a == arity and inspect(m) == module and
          inspect(caller) != module(from)
      end)

    called_elsewhere? and MapSet.member?(quoted_names(ctx, module(from)), name)
  end

  defp quoted_names(ctx, module) do
    ctx
    |> tree(ctx.file_of[module])
    |> Macro.prewalker()
    |> Enum.reduce(MapSet.new(), fn
      {:quote, _, args}, acc when is_list(args) -> MapSet.union(acc, called_names(args))
      _node, acc -> acc
    end)
  end

  # At least one resolved call supports the edge.
  defp added_rule({from, to}, _evidence, ctx) do
    {_module, name, _arity} = split(to)
    caller = module(from)

    cond do
      MapSet.member?(all_names(ctx, ctx.file_of[caller]), name) -> :named_in_source
      not defined_module?(caller, ctx) -> :generated_module
      named_in_template?(name, ctx) -> :named_in_template
      at_macro_call?({from, to}, caller, ctx) -> :macro_expansion
      true -> nil
    end
  end

  defp named_in_template?(name, ctx), do: MapSet.member?(ctx.template_names, name)

  # The tracer recorded a macro call on a line the call was made from, or no
  # line, as for code that only a macro has.
  defp at_macro_call?(pair, caller, ctx) do
    ctx.call_lines
    |> Map.get(pair, [])
    |> Enum.any?(&(&1 == nil or MapSet.member?(ctx.macro_lines, {caller, &1})))
  end

  # ---------------------------------------------------------------------------
  # Pairs of modules
  # ---------------------------------------------------------------------------

  defp compare_modules(graph, derived, ctx) do
    module? = &(is_map_key(ctx.modules, &1) and is_map_key(ctx.file_of, &1))

    today =
      for %{v1: from, v2: to, label: label} <- Graph.edges(graph),
          not match?({:supervises, _}, label),
          module?.(from) and module?.(to) and from != to,
          do: {{from, to}, label}

    referenced =
      for {kind, target, _name, _arity, caller, _function, _line} <- ctx.events,
          from = inspect(caller),
          to = inspect(target),
          from != to and module?.(from) and module?.(to),
          do: {{from, to}, kind}

    called =
      for {from, to, evidence} <- derived.edges,
          from = module(from),
          to = module(to),
          from != to and module?.(from) and module?.(to),
          do: {{from, to}, evidence}

    declared =
      for {from, infos} <- ctx.modules,
          %{behaviours: behaviours} <- infos,
          to <- Enum.map(behaviours, &inspect/1),
          from != to and module?.(from) and module?.(to),
          do: {{from, to}, :behaviour}

    typed =
      for {_, infos} <- ctx.modules,
          %{refs: refs} <- infos,
          {:type, {from, _, _}, to, _line} <- refs,
          module?.(from) and module?.(to),
          do: {{from, to}, :type}

    records = Enum.uniq(referenced ++ called ++ declared ++ typed)
    pairs = MapSet.new(records, &elem(&1, 0))

    difference(
      today,
      records,
      &missing_module_rule(&1, &2, pairs, ctx),
      &added_module_rule(&1, &2, ctx)
    )
  end

  defp missing_module_rule({from, to}, _labels, pairs, ctx) do
    siblings =
      for {module, _} <- ctx.modules, ctx.file_of[module] == ctx.file_of[from], do: module

    cond do
      Enum.any?(siblings, &(&1 != from and (&1 == to or MapSet.member?(pairs, {&1, to})))) ->
        :first_module_of_file

      quoted_module?(from, to, ctx) ->
        :quoted_code

      prefix_only?(from, to, ctx) ->
        :alias_prefix

      other_module?(from, to, ctx) ->
        :other_module

      true ->
        nil
    end
  end

  defp prefix_only?(from, to, ctx) do
    last = to |> String.split(".") |> List.last() |> String.to_atom()

    {_tree, {prefix?, named?}} =
      ctx
      |> tree(ctx.file_of[from])
      |> Macro.prewalk({false, false}, fn
        {{:., _, [{:__aliases__, _, base}, :{}]}, _, names}, {prefix?, named?} ->
          {names, {prefix? or List.last(base) == last, named?}}

        {:__aliases__, _, names} = node, {prefix?, named?} ->
          {node, {prefix?, named? or List.last(names) == last}}

        node, acc ->
          {node, acc}
      end)

    prefix? and not named?
  end

  # The compiler resolved that last name to another module, never to this one.
  defp other_module?(from, to, ctx) do
    last = to |> String.split(".") |> List.last()

    Enum.any?(ctx.events, fn {_kind, target, _f, _a, caller, _function, _line} ->
      target = inspect(target)
      inspect(caller) == from and target != to and String.ends_with?(target, "." <> last)
    end)
  end

  defp quoted_module?(from, to, ctx) do
    last = to |> String.split(".") |> List.last() |> String.to_atom()

    ctx
    |> tree(ctx.file_of[from])
    |> Macro.prewalker()
    |> Enum.any?(fn
      {:quote, _, args} when is_list(args) ->
        args
        |> Macro.prewalker()
        |> Enum.any?(&(match?({:__aliases__, _, [_ | _]}, &1) and List.last(elem(&1, 2)) == last))

      _node ->
        false
    end)
  end

  defp added_module_rule({from, to}, _evidence, ctx) do
    last = to |> String.split(".") |> List.last()

    cond do
      String.contains?(source(ctx, ctx.file_of[from]), last) -> :named_in_source
      not defined_module?(from, ctx) -> :generated_module
      Enum.any?(ctx.templates, &(&1 =~ ~r/\b#{last}\b/)) -> :named_in_template
      at_macro_call?({from, to}, from, ctx) -> :macro_expansion
      true -> nil
    end
  end

  # ---------------------------------------------------------------------------
  # Dead code
  # ---------------------------------------------------------------------------

  defp compare_dead_code(graph, project_path, derived, ctx) do
    {:ok, %{dead: dead}} = Metrics.dead_code(graph, project_path)

    today =
      for f <- dead, MapSet.member?(ctx.files, f.file), into: MapSet.new(), do: vertex(f)

    reached = MapSet.new(derived.edges, &elem(&1, 1))

    ignored =
      for {file, %{modules: modules}} <- ctx.asts,
          String.contains?(source(ctx, file), "@dead_code_ignore"),
          %{name: name} <- modules,
          do: name

    candidates =
      for f <- ctx.entries,
          not is_map_key(f, :generated) and f.type != :defmacrop,
          f.module not in ignored,
          into: MapSet.new(),
          do: vertex(f)

    evidence = Enum.group_by(derived.edges, &elem(&1, 1), &elem(&1, 2))
    callers = Enum.group_by(derived.edges, &elem(&1, 1), &elem(&1, 0))
    tested = called_in_uncompiled(ctx)

    # Without the inferred edges these have no use at all.
    unresolved =
      candidates
      |> MapSet.difference(tested)
      |> Enum.filter(&inferred?(Map.get(evidence, &1, [])))

    {kept, unreached} = Enum.split_with(unresolved, &is_map_key(evidence, &1))

    named_in =
      for function <- unreached, places = named_in(function, ctx), places != [], into: %{} do
        {function, places}
      end

    unnamed = unreached -- Map.keys(named_in)
    {not_started, unnamed} = Enum.split_with(unnamed, &MapSet.member?(derived.unstarted, &1))

    not_determined =
      for function <- unnamed, places = atom_places(function, ctx), places != [], into: %{} do
        {function, places}
      end

    records = MapSet.new(unnamed -- Map.keys(not_determined))
    apart = %{named_in: named_in, not_determined: not_determined, not_started: not_started}

    %{
      today: MapSet.size(today),
      records: MapSet.size(records),
      only_uncompiled:
        candidates |> MapSet.difference(reached) |> MapSet.intersection(tested) |> Enum.sort(),
      named_in: with_places(named_in),
      not_determined: with_places(not_determined),
      not_started: Enum.sort(not_started),
      kept_by_inferred:
        kept
        |> Enum.reject(&(named_in(&1, ctx) != []))
        |> Enum.group_by(
          &rule_names(evidence[&1]),
          &%{function: &1, from: Enum.uniq(callers[&1])}
        ),
      no_longer_reported:
        today
        |> MapSet.difference(records)
        |> Enum.group_by(&gone_reason(&1, tested, apart, evidence), & &1),
      newly_reported:
        records
        |> MapSet.difference(today)
        |> Enum.group_by(&(dead_rule(&1, ctx) || :unexplained), & &1)
    }
  end

  defp with_places(functions),
    do: for({function, places} <- functions, do: %{function: function, places: places})

  defp gone_reason(function, tested, apart, evidence) do
    cond do
      is_map_key(apart.named_in, function) -> :named_in
      is_map_key(apart.not_determined, function) -> :not_determined
      function in apart.not_started -> :not_started
      evidence[function] && not inferred?(evidence[function]) -> :call
      evidence[function] -> rule_names(evidence[function])
      MapSet.member?(tested, function) -> :only_uncompiled
      true -> :unexplained
    end
  end

  # Where a script, service definition or CI file names the function together
  # with its module. The last segment of a module name is enough only when no
  # other module of the project ends in it.
  defp named_in(function, ctx) do
    {module, name, _arity} = split(function)
    last = last_segment(module)
    modules = if ctx.last_segments[last] == 1, do: Enum.uniq([module, last]), else: [module]
    modules = Enum.map_join(modules, "|", &Regex.escape/1)
    named = Regex.compile!("(?<![\\w.])(?:#{modules})\\.#{Regex.escape(name)}(?![\\w?!])")

    for {file, lines} <- ctx.scripts,
        {line, number} <- lines,
        line =~ named,
        do: "#{file}:#{number}"
  end

  # Where the name stands as an atom, when nothing in the project calls a
  # function of that name: the atom may reach apply/3 at run time, or not.
  defp atom_places(function, ctx) do
    {_module, name, _arity} = split(function)
    called? = Enum.any?(ctx.names, fn {_file, names} -> MapSet.member?(names.called, name) end)

    if called? or named_in_template?(name, ctx) or
         MapSet.member?(ctx.entry_points, split(function)) do
      []
    else
      for {file, %{atoms: %{^name => lines}}} <- Enum.sort(ctx.names),
          line <- lines,
          do: "#{Path.relative_to(file, ctx.project_path)}:#{line}"
    end
  end

  # Why the present detector, which matches by name, took it for used.
  defp dead_rule(function, ctx) do
    {module, name, _arity} = split(function)
    called = for {file, %{called: names}} <- ctx.names, MapSet.member?(names, name), do: file

    cond do
      MapSet.member?(ctx.entry_points, split(function)) -> nil
      called == [] and named_in_template?(name, ctx) -> nil
      called == [] -> :not_named
      called == [ctx.file_of[module]] and calls_itself?(function, ctx) -> :calls_itself
      Enum.all?(called, &other_function?(&1, function, ctx)) -> :name_of_another
      true -> nil
    end
  end

  defp calls_itself?(function, ctx) do
    ctx.modules
    |> Map.get(module(function), [])
    |> Enum.flat_map(& &1.refs)
    |> Enum.any?(fn
      {:call, from, to, _line} ->
        Edges.fold(to, ctx.fold) == split(function) and
          Edges.fold(from, ctx.fold) == split(function)

      _other ->
        false
    end)
  end

  # The compiler saw calls of that name in the file, none of them to this one.
  # In a file that is not compiled only the number of arguments can tell.
  defp other_function?(file, function, ctx) do
    {module, name, arity} = mfa = split(function)

    if MapSet.member?(ctx.files, file) do
      callers = for {m, ^file} <- ctx.file_of, into: MapSet.new(), do: m

      resolved =
        for {_kind, m, f, a, caller, _function, _line} <- ctx.events,
            f != nil and to_string(f) == name,
            MapSet.member?(callers, inspect(caller)),
            do: {inspect(m), a}

      resolved != [] and {module, arity} not in resolved
    else
      arities = for {_m, ^name, a} <- calls(Map.take(ctx.asts, [file])), do: a

      defaults = default_arities(mfa, ctx)

      arities != [] and Enum.all?(arities, &(&1 not in [arity | defaults]))
    end
  end

  defp calls(asts) do
    for {module, name, arity} <- Metrics.collect_all_calls(asts),
        do: {module, to_string(name), arity}
  end

  # Called in tests, or in `.ex` files outside the compile paths. The records
  # hold neither; a reader of source text has to find these.
  defp called_in_uncompiled(ctx) do
    uncompiled = Map.reject(ctx.asts, fn {file, _} -> MapSet.member?(ctx.files, file) end)

    calls =
      uncompiled
      |> Metrics.collect_all_calls()
      |> ModuleImports.expand_local_calls(ModuleImports.by_module(ctx.asts))

    called =
      for {module, name, arity} <- calls,
          into: MapSet.new(),
          do: fold(Edges.vertex({module, name, arity}), ctx)

    MapSet.intersection(called, ctx.functions)
  end

  # ---------------------------------------------------------------------------
  # Callbacks
  # ---------------------------------------------------------------------------

  # Each environment's edges against that environment's modules.
  defp check_callbacks(environments, derived, ctx) do
    checks =
      for {{_env, %{ebin_dirs: dirs}}, edges} <- Enum.zip(environments, derived.per_environment) do
        callbacks = for {behaviour, function, :callback} <- edges, do: {behaviour, function}
        {callbacks, callbacks |> Enum.map(&callback(&1, ctx)) |> CallbackCheck.failures(dirs)}
      end

    failed = Enum.uniq(for {_, {:ok, failures}} <- checks, failure <- failures, do: failure)

    %{
      checked: checks |> Enum.flat_map(&elem(&1, 0)) |> Enum.uniq() |> length(),
      failed: Enum.group_by(failed, & &1.reason),
      not_run: Enum.count(checks, &match?({_, {:error, _}}, &1))
    }
  end

  defp callback({behaviour, function}, ctx) do
    {module, name, arity} = mfa = split(function)
    {behaviour, module, name, [arity | default_arities(mfa, ctx)]}
  end

  defp default_arities(mfa, ctx) do
    for {{_, _, arity} = short, _} <- ctx.fold.wrappers,
        Edges.fold(short, ctx.fold) == mfa,
        do: arity
  end

  # ---------------------------------------------------------------------------
  # Source text
  # ---------------------------------------------------------------------------

  defp all_names(ctx, file) do
    case ctx.names do
      %{^file => %{called: called, atoms: atoms}} ->
        MapSet.union(called, MapSet.new(Map.keys(atoms)))

      _no_source ->
        MapSet.new()
    end
  end

  defp file_names(file, data) do
    case SourceTree.tree(file, data) do
      {:ok, tree} -> source_names(tree)
      {:error, _reason} -> %{called: MapSet.new(), atoms: %{}}
    end
  end

  @definitions [:def, :defp, :defmacro, :defmacrop, :defdelegate, :defguard, :defguardp]
  @attributes [:spec, :callback, :macrocallback, :type, :typep, :opaque, :doc, :moduledoc]

  defp called_names(tree), do: source_names(tree).called

  # The names called, and those written as an atom or read as a field, outside
  # the heads and specifications of definitions.
  defp source_names(tree) do
    {_tree, names} = Macro.prewalk(tree, [], fn node, names -> names(node, names) end)

    %{
      called: for({:called, name} <- names, into: MapSet.new(), do: to_string(name)),
      atoms:
        names
        |> Enum.filter(&match?({:atom, _, _}, &1))
        |> Enum.uniq()
        |> Enum.sort()
        |> Enum.group_by(&to_string(elem(&1, 1)), &elem(&1, 2))
    }
  end

  defp names({:@, _, [{attribute, _, _}]}, names) when attribute in @attributes,
    do: {nil, names}

  # The name of any other attribute is no function name; its value may be.
  defp names({:@, _, [{_attribute, _, value}]}, names),
    do: {if(is_list(value), do: value), names}

  defp names({definition, meta, [head | body]}, names) when definition in @definitions,
    do: {{:__block__, meta, [arguments(head) | body]}, names}

  defp names({{:., _, [left, name]}, meta, _} = node, names) when is_atom(name) do
    field? = meta[:no_parens] == true and not match?({:__aliases__, _, _}, left)
    {node, [if(field?, do: {:atom, name, meta[:line]}, else: {:called, name}) | names]}
  end

  # The module may be known only at run time: the function is named here.
  # The parser wraps every literal, which gives it a line.
  defp names({:__block__, meta, [name]}, names) when is_atom(name),
    do: {{:__block__, [], []}, [{:atom, name, meta[:line]} | names]}

  defp names({:apply, _, args} = node, names) when is_list(args) do
    applied = args |> Macro.prewalker() |> Enum.filter(&is_atom/1)
    {node, Enum.map(applied, &{:called, &1}) ++ names}
  end

  defp names({name, _, args} = node, names) when is_atom(name) and is_list(args),
    do: {node, [{:called, name} | names]}

  # `&name/1` holds the name as a variable.
  defp names({:/, _, [{name, _, context}, _]} = node, names)
       when is_atom(name) and is_atom(context),
       do: {node, [{:called, name} | names]}

  defp names(text, names) when is_binary(text),
    do: {text, Enum.map(template_names(text), &{:called, &1}) ++ names}

  defp names(node, names), do: {node, names}

  defp arguments({:when, _, [head | guards]}), do: [arguments(head) | guards]
  defp arguments({_name, _, args}) when is_list(args), do: args
  defp arguments(_head), do: []

  # `~H` text names components and calls.
  defp template_names(text) do
    if String.contains?(text, ["<", "{"]) do
      ~r/(?<=[.&])[a-z_]\w*[?!]?|[a-z_]\w*[?!]?(?=\()/ |> Regex.scan(text) |> List.flatten()
    else
      []
    end
  end

  # Scripts, compose and CI files, in the project's own folders.
  defp scripts(project_path) do
    for glob <- ["*", "{rel,scripts,bin,docker,deploy,ci,.github,.gitlab}/**/*"],
        file <- Path.wildcard(Path.join(project_path, glob), match_dot: true),
        file =~ ~r/\.(sh|bash|yml|yaml)$|(Dockerfile|Makefile|Procfile)[^\/]*$/,
        File.regular?(file) do
      lines = file |> File.read!() |> String.split("\n") |> Enum.with_index(1)
      {Path.relative_to(file, project_path), lines}
    end
  end

  defp templates(project_path) do
    for file <- Path.wildcard(Path.join(project_path, "lib/**/*.{heex,eex}")),
        do: File.read!(file)
  end

  defp tree(ctx, file) do
    case SourceTree.tree(file, Map.get(ctx.asts, file, %{})) do
      {:ok, tree} -> tree
      {:error, _reason} -> nil
    end
  end

  defp source(ctx, file) do
    case SourceTree.source(file, Map.get(ctx.asts, file, %{})) do
      {:ok, text} -> text
      {:error, _reason} -> ""
    end
  end

  defp vertex(%{module: module, name: name, arity: arity}),
    do: Edges.vertex({module, name, arity})

  defp split(vertex) do
    [_, module, name, arity] = Regex.run(~r/^(.+)\.([^.\/]+)\/(\d+)$/, vertex)
    {module, name, String.to_integer(arity)}
  end

  defp module(vertex) do
    case Regex.run(~r/^(.+)\.[^.\/]+\/\d+$/, vertex) do
      [_, module] -> module
      nil -> vertex
    end
  end

  # ---------------------------------------------------------------------------
  # Counts
  # ---------------------------------------------------------------------------

  defp count(value) when is_map(value), do: Map.new(value, fn {k, v} -> {k, count(v)} end)
  defp count(value) when is_list(value), do: length(value)
  defp count(value), do: value

  defp used_rules(sections) do
    used =
      for {_section, parts} <- sections,
          {_part, groups} when is_map(groups) <- parts,
          {rule, _} <- groups,
          name <- rule |> to_string() |> String.split("+"),
          uniq: true,
          do: name

    Map.filter(@rules, fn {rule, _text} -> to_string(rule) in used end)
  end
end
