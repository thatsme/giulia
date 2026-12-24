defmodule Giulia.Compiled.Edges do
  @moduledoc """
  Edges between a project's functions, derived from its call records.

  An edge is `{from, to, evidence}`. `to` is always a function defined in the
  project's source. `from` is one too, or the name of a module when the code
  stands in a module body, in a function the compiler generated, or in a
  behaviour's dispatch. The evidence says where the edge comes from:

    * `:call` - a call or capture in compiled code;
    * `:trace` - a macro call, or a call made while compiling;
    * `:callback` - the module declares the behaviour that defines the function;
    * `:mfa` - named in data as `{Mod, :fun, args}`; `:mfa_prepended` when the
      function takes more arguments than `args` has, as the holder of the tuple
      may put its own before them;
    * `:layout`, `:route` - a Phoenix layout, and the function of a route;
    * `:mf` - named as `{Mod, :fun}` in a function the source does not contain,
      where a framework wrote it: a route or a component. In a function of the
      source the same pair is as often a storage key, and gives no edge;
    * `:started` - the start function a generated `child_spec/1` names, from the
      code that gives the module to a supervisor. That child specification alone
      is no evidence: every `use GenServer` generates one;
    * `:use_atom`, `:child_spec`, `:view_render`, `:render_errors`,
      `:logger_handler`, `:plug_init` - the conventions of
      `docs/plans/compiled-call-records.md`, which no compiled file states.

  A function with default arguments is one function: the shorter arities the
  compiler generates are folded into the one written in source, and an edge
  from a function to itself is no edge.
  """

  alias Giulia.Compiled.BeamReader

  @type edge :: {String.t(), String.t(), atom()}
  @type result :: %{
          edges: MapSet.t(edge()),
          unstarted: MapSet.t(String.t()),
          unknown_behaviours: [String.t()]
        }
  @type function_entry :: %{
          required(:module) => String.t(),
          required(:name) => atom() | String.t(),
          required(:arity) => non_neg_integer(),
          optional(atom()) => term()
        }

  @doc """
  Derive the edges. `functions` are the functions of the source
  (`Giulia.Context.Store.Query.list_functions/2`); `uses` the
  `{module, name}` pairs of `use Mod, :name` lines, and `error_views` the
  modules named under `render_errors` in the configuration.
  """
  @spec build(Giulia.Compiled.Records.t(), [function_entry()], keyword()) :: result()
  def build(records, functions, opts \\ []) do
    modules = for {_file, %{modules: modules}} <- records.files, module <- modules, do: module
    ctx = context(modules, functions)
    callbacks = behaviour_callbacks(modules, records.ebin_dirs)
    {started, unstarted} = start_functions(modules, ctx)

    edges =
      Enum.concat([
        reference_edges(modules, ctx),
        started,
        trace_edges(records, ctx),
        callback_edges(modules, callbacks, ctx),
        convention_edges(modules, ctx),
        use_atom_edges(modules, Keyword.get(opts, :uses, []), ctx),
        error_view_edges(Keyword.get(opts, :error_views, []), ctx)
      ])
      |> MapSet.new()

    %{
      edges: edges |> MapSet.union(plug_init_edges(edges, ctx)),
      unstarted: unstarted,
      unknown_behaviours: for({behaviour, :unknown} <- callbacks, do: inspect(behaviour))
    }
  end

  @doc "The vertex name of a function."
  @spec vertex({String.t(), String.t() | atom(), non_neg_integer()}) :: String.t()
  def vertex({module, name, arity}), do: "#{module}.#{name}/#{arity}"

  @doc """
  Map a `{module, name, arity}` to the function written in source it stands
  for, or `nil`: itself, or the one whose default arguments generated it.
  """
  @spec fold(BeamReader.mfa_name(), map()) :: BeamReader.mfa_name() | nil
  def fold(mfa, ctx) do
    cond do
      MapSet.member?(ctx.defined, mfa) -> mfa
      is_map_key(ctx.wrappers, mfa) -> fold(ctx.wrappers[mfa], ctx)
      true -> nil
    end
  end

  @doc "What `fold/2` needs to know about the project."
  @spec context([BeamReader.module_info()], [function_entry()]) :: map()
  def context(modules, functions) do
    defined = MapSet.new(functions, &{&1.module, to_string(&1.name), &1.arity})

    %{
      defined: defined,
      by_name: Enum.group_by(defined, fn {m, f, _} -> {m, f} end),
      wrappers: modules |> Enum.map(& &1.wrappers) |> Enum.reduce(%{}, &Map.merge/2)
    }
  end

  defp reference_edges(modules, ctx) do
    for %{refs: refs} <- modules,
        {kind, from, target, _line} <- refs,
        kind in [:call, :mfa, :layout, :route] or (kind == :mf and is_nil(fold(from, ctx))),
        not (kind == :mfa and generated_child_spec?(from, ctx)),
        {to, evidence} <- targets(kind, target, ctx),
        edge <- edge(from, to, evidence, ctx),
        do: edge
  end

  defp generated_child_spec?({_module, name, arity} = from, ctx),
    do: {name, arity} == {"child_spec", 1} and is_nil(fold(from, ctx))

  # The functions generated child specifications start: edges from the code that
  # hands the module over, and the functions of modules nothing hands over.
  defp start_functions(modules, ctx) do
    starters = starters(modules)

    started =
      for %{module: module, refs: refs} <- modules,
          {:mfa, from, target, _line} <- refs,
          generated_child_spec?(from, ctx),
          {to, _evidence} <- targets(:mfa, target, ctx),
          uniq: true do
        edges = starters |> Map.get(module, []) |> Enum.flat_map(&edge(&1, to, :started, ctx))
        {vertex(to), edges}
      end

    unstarted = for {function, []} <- started, into: MapSet.new(), do: function
    {Enum.flat_map(started, &elem(&1, 1)), unstarted}
  end

  # Per module, the functions that give it to a supervisor, as `{Mod, arg}` or,
  # where another module starts children, as `Mod`; or that call its child_spec/1.
  defp starters(modules) do
    pairs =
      for %{module: owner, refs: refs} <- modules,
          starts_children? = Enum.any?(refs, &match?({:supervisor, _, _, _}, &1)),
          {kind, from, target, _line} <- refs,
          module = handed_over(kind, target, owner, starts_children?),
          do: {module, from}

    pairs |> Enum.uniq() |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp handed_over(:child, module, _owner, _starts_children?), do: module

  defp handed_over(:module, module, owner, true) when module != owner, do: module

  defp handed_over(kind, {module, "child_spec", 1}, owner, _starts_children?)
       when kind in [:call, :mfa] and module != owner,
       do: module

  defp handed_over(_kind, _target, _owner, _starts_children?), do: nil

  defp targets(:call, target, ctx),
    do: for(to <- List.wrap(fold(target, ctx)), do: {to, :call})

  # A route to a controller names an action; to any other plug, its options.
  defp targets(:route, {module, _opts, 2} = action, ctx) do
    case fold(action, ctx) do
      nil ->
        for mfa <- [{module, "call", 2}, {module, "init", 1}],
            to = fold(mfa, ctx),
            do: {to, :route}

      action ->
        [{action, :route}]
    end
  end

  defp targets(:layout, {module, name, :any}, ctx),
    do: for(to <- List.wrap(fold({module, name, 1}, ctx)), do: {to, :layout})

  defp targets(:mf, {module, name, :any}, ctx),
    do: for(to <- Map.get(ctx.by_name, {module, name}, []), do: {to, :mf})

  defp targets(:mfa, {module, name, arity}, ctx) do
    case arity != :any && fold({module, name, arity}, ctx) do
      found when is_tuple(found) ->
        [{found, :mfa}]

      _none ->
        for {_, _, defined} = to <- Map.get(ctx.by_name, {module, name}, []),
            arity == :any or defined > arity,
            do: {to, :mfa_prepended}
    end
  end

  defp trace_edges(records, ctx) do
    for {_file, %{events: events}} <- records.files,
        {_kind, module, name, arity, caller_module, caller, _line} when not is_nil(name) <- events,
        to = fold({inspect(module), to_string(name), arity}, ctx),
        edge <- edge(caller(caller_module, caller), to, :trace, ctx),
        do: edge
  end

  defp caller(module, {name, arity}), do: {inspect(module), to_string(name), arity}
  defp caller(module, nil), do: {inspect(module), "", 0}

  defp callback_edges(modules, callbacks, ctx) do
    for %{module: module, behaviours: behaviours} <- modules,
        behaviour <- behaviours,
        is_list(callbacks[behaviour]),
        {name, arity} <- callbacks[behaviour],
        to = fold({module, name, arity}, ctx),
        do: {inspect(behaviour), vertex(to), :callback}
  end

  defp behaviour_callbacks(modules, ebin_dirs) do
    modules
    |> Enum.flat_map(& &1.behaviours)
    |> Enum.uniq()
    |> Map.new(&{&1, BeamReader.callbacks(&1, ebin_dirs)})
  end

  defp convention_edges(modules, ctx) do
    handler_callbacks = BeamReader.callbacks(:logger_handler, [])

    Enum.flat_map(modules, fn %{refs: refs} ->
      named = for {:module, _from, module, _line} <- refs, uniq: true, do: module
      starts_children? = Enum.any?(refs, &match?({:supervisor, _, _, _}, &1))

      for {kind, from, target, _line} <- refs,
          kind != :module or starts_children?,
          {to, evidence} <- convention(kind, from, target, named, handler_callbacks),
          to = fold(to, ctx),
          edge <- edge(from, to, evidence, ctx),
          do: edge
    end)
  end

  defp convention(:module, {module, _, _}, module, _named, _handler), do: []
  defp convention(:module, _from, module, _, _), do: [{{module, "child_spec", 1}, :child_spec}]
  defp convention(:child, _from, module, _, _), do: [{{module, "child_spec", 1}, :child_spec}]

  defp convention(:render, _from, {_, view, 1}, named, _),
    do: Enum.map(named, &{{&1, view, 1}, :view_render})

  defp convention(:handler, _from, module, _named, callbacks) when is_list(callbacks),
    do: Enum.map(callbacks, fn {name, arity} -> {{module, name, arity}, :logger_handler} end)

  defp convention(_kind, _from, _target, _named, _handler), do: []

  defp use_atom_edges(modules, uses, ctx) do
    applying =
      for %{refs: refs} <- modules,
          {:use_apply, _, module, _} <- refs,
          into: MapSet.new(),
          do: module

    for {user, module, name} <- uses,
        MapSet.member?(applying, module),
        to = fold({module, to_string(name), 0}, ctx),
        do: {user, vertex(to), :use_atom}
  end

  defp error_view_edges(modules, ctx) do
    for module <- modules,
        to = fold({module, "render", 2}, ctx),
        do: {"config", vertex(to), :render_errors}
  end

  # A module whose call/2 is called by generated code, a plug pipeline, has its
  # init/1 called: while compiling (`init_mode: :compile`) or at run time.
  # Hand-written code that calls some call/2 calls init/1 itself, or has none.
  defp plug_init_edges(edges, ctx) do
    for {from, to, evidence} <- edges,
        evidence in [:call, :mf] and not String.contains?(from, "/"),
        String.ends_with?(to, ".call/2"),
        init = {String.replace_suffix(to, ".call/2", ""), "init", 1},
        MapSet.member?(ctx.defined, init),
        into: MapSet.new(),
        do: {from, vertex(init), :plug_init}
  end

  defp edge({module, _, _} = from, to, evidence, ctx) do
    case fold(from, ctx) do
      ^to -> []
      nil -> [{module, vertex(to), evidence}]
      function -> [{vertex(function), vertex(to), evidence}]
    end
  end
end
