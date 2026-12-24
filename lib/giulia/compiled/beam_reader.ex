defmodule Giulia.Compiled.BeamReader do
  @moduledoc """
  Reads calls, literals and behaviours from compiled modules.

  A `.beam` file is read as data and never loaded, so a project's code cannot
  run in the daemon or replace one of its modules. A module compiled without
  debug information has no readable code and is returned as unreadable.

  A reference is `{kind, caller, target, line}`; functions are
  `{module, name, arity}` with the names as they are written in source: a
  macro has the arity of its definition, and the originals Phoenix keeps under
  a changed name (`"input (overridable 1)"`) have the name of the function they
  come from. The kinds:

    * `:call` - a call or a capture;
    * `:mfa` - `{Mod, :fun, args}`, or the three as consecutive arguments; the
      arity is the length of `args`, or `:any` when it is not a literal list.
      `{Mod, :fun, 2}` has arity 2. Another literal in the place of `args`
      makes it something else, such as `GenServer.call(Mod, :status, 5_000)`;
    * `:mf` - `{Mod, :fun}`, arity `:any`;
    * `:layout` - `{Mod, :fun}` as a `layout:` value or given to `put_layout/2`
      and `put_root_layout/2`, arity `:any`;
    * `:route` - the function of a route in a router's `__routes__/0`, or the
      plug a `Plug.Router` forwards to, without a function;
    * `:module` - a project module as a value; the target is the module name;
    * `:type` - a type of `Mod` in a type or specification;
    * `:child` - `{Mod, arg}` given to a supervisor's `start_child/2`;
    * `:supervisor` - a call that starts a supervisor or one of its children;
    * `:render`, `:handler`, `:use_apply` - the calls behind the conventions of
      Phoenix controllers, `:logger` handlers and `use Mod, :name`.
  """

  @type mfa_name :: {String.t(), String.t(), non_neg_integer() | :any}
  @type ref :: {atom(), mfa_name(), mfa_name() | String.t(), non_neg_integer()}
  @type module_info :: %{
          module: String.t(),
          source: String.t(),
          functions: [mfa_name()],
          wrappers: %{mfa_name() => mfa_name()},
          behaviours: [module()],
          refs: [ref()]
        }

  @doc """
  Read one compiled module. `project_modules` are the modules whose functions
  are recorded as targets.
  """
  @spec read(String.t(), MapSet.t(module())) :: {:ok, module_info()} | {:error, term()}
  def read(beam, project_modules) do
    with {:ok, module, forms} <- forms(beam) do
      functions = for {:function, _, name, arity, clauses} <- forms, do: {name, arity, clauses}

      {:ok,
       %{
         module: inspect(module),
         source: source(beam),
         functions: Enum.map(functions, fn {name, arity, _} -> function(module, name, arity) end),
         wrappers: wrappers(module, functions),
         behaviours:
           for({:attribute, _, key, value} <- forms, key in [:behaviour, :behavior], do: value),
         refs: refs(module, forms, functions, project_modules)
       }}
    end
  end

  @doc "The module a `.beam` file holds, from its file name."
  @spec module_of(String.t()) :: module()
  def module_of(beam), do: beam |> Path.basename(".beam") |> String.to_atom()

  @doc "The source file a `.beam` was compiled from, or an empty string."
  @spec source(String.t()) :: String.t()
  def source(beam) do
    case :beam_lib.chunks(String.to_charlist(beam), [:compile_info]) do
      {:ok, {_module, [compile_info: info]}} -> info |> Keyword.get(:source, ~c"") |> to_string()
      {:error, :beam_lib, _reason} -> ""
    end
  end

  @doc """
  The callbacks of `behaviour` as `{name, arity}`, read from its compiled file
  in one of `ebin_dirs`, or from the running Elixir and OTP. `:unknown` when
  the file is missing or has no debug information.
  """
  @spec callbacks(module(), [String.t()]) :: [{String.t(), non_neg_integer()}] | :unknown
  def callbacks(behaviour, ebin_dirs) do
    beam = Enum.find_value(ebin_dirs, &existing(Path.join(&1, "#{behaviour}.beam")))

    case beam && forms(beam) do
      {:ok, _module, forms} ->
        for {:attribute, _, key, {{name, arity}, _}} <- forms,
            key in [:callback, :macrocallback],
            do: name_arity(name, arity)

      {:error, _reason} ->
        :unknown

      nil ->
        platform_callbacks(behaviour)
    end
  end

  defp existing(path), do: if(File.regular?(path), do: path)

  # Elixir and OTP modules are the daemon's own, already part of its code. The
  # file is looked up by name: a protocol the daemon runs may be loaded from
  # its own build, consolidated.
  defp platform_callbacks(behaviour) do
    if platform_module?(behaviour) and Code.ensure_loaded?(behaviour) and
         function_exported?(behaviour, :behaviour_info, 1) do
      for {name, arity} <- behaviour.behaviour_info(:callbacks), do: name_arity(name, arity)
    else
      :unknown
    end
  end

  defp platform_module?(module) do
    elixir = :elixir |> :code.lib_dir() |> to_string() |> Path.dirname()
    otp = to_string(:code.lib_dir())

    Enum.any?([elixir, otp], fn root ->
      Path.wildcard(Path.join(root, "*/ebin/#{module}.beam")) != []
    end)
  end

  defp forms(beam) do
    case :beam_lib.chunks(String.to_charlist(beam), [:debug_info]) do
      {:ok, {module, [debug_info: {:debug_info_v1, backend, data}]}} ->
        case backend.debug_info(:erlang_v1, module, data, []) do
          {:ok, forms} -> {:ok, module, forms}
          {:error, reason} -> {:error, reason}
        end

      {:ok, {_module, [debug_info: :no_debug_info]}} ->
        {:error, :no_debug_info}

      {:error, :beam_lib, reason} ->
        {:error, reason}
    end
  end

  # The compiler implements `def f(a, b \\ 1)` as an f/1 whose only clause
  # calls f/2. A hand-written f/1 can look the same, so whoever folds these
  # must first check that the source does not define it.
  defp wrappers(module, functions) do
    for {name, arity, [{:clause, _, _, [], [{:call, _, {:atom, _, name}, args}]}]} <- functions,
        length(args) > arity,
        into: %{},
        do: {function(module, name, arity), function(module, name, length(args))}
  end

  defp refs(module, forms, functions, project_modules) do
    functions
    |> Enum.reject(fn {name, _, _} -> name == :__info__ end)
    |> Enum.reduce([], fn {name, arity, clauses}, acc ->
      walk(clauses, {module, name, arity}, project_modules, acc)
    end)
    |> Enum.map(fn {kind, {m, f, a}, target, line} -> {kind, function(m, f, a), target, line} end)
    |> Enum.uniq()
    |> Kernel.++(type_refs(module, forms, project_modules))
  end

  # Types and specifications name modules too: `Mod.type()`.
  defp type_refs(module, forms, project_modules) do
    for {:attribute, _, kind, type} <- forms,
        kind in [:spec, :type, :opaque, :callback],
        {target, line} <- remote_types(type),
        target != module and MapSet.member?(project_modules, target),
        uniq: true,
        do: {:type, {inspect(module), "", 0}, inspect(target), line}
  end

  defp remote_types({:remote_type, anno, [{:atom, _, module}, _name, args]}),
    do: [{module, line(anno)} | remote_types(args)]

  defp remote_types(node) when is_tuple(node), do: node |> Tuple.to_list() |> remote_types()
  defp remote_types([head | tail]), do: remote_types(head) ++ remote_types(tail)
  defp remote_types(_other), do: []

  defp walk({:call, anno, {:remote, _, {:atom, _, m}, {:atom, _, f}}, args}, from, mods, acc) do
    acc = call(acc, mods, from, {m, f, length(args)}, line(anno))

    conventions = convention({m, f}, args, from, mods)
    acc = Enum.map(conventions, fn {kind, to} -> {kind, from, to, line(anno)} end) ++ acc

    walk(args, from, mods, consecutive(args, from, mods, line(anno), acc))
  end

  defp walk({:call, anno, {:atom, _, f}, args}, {m, _, _} = from, mods, acc) do
    acc = call(acc, mods, from, {m, f, length(args)}, line(anno))
    walk(args, from, mods, consecutive(args, from, mods, line(anno), acc))
  end

  defp walk({:fun, anno, {:function, f, arity}}, {m, _, _} = from, mods, acc) when is_atom(f),
    do: call(acc, mods, from, {m, f, arity}, line(anno))

  defp walk(
         {:fun, anno, {:function, {:atom, _, m}, {:atom, _, f}, {:integer, _, arity}}},
         from,
         mods,
         acc
       ),
       do: call(acc, mods, from, {m, f, arity}, line(anno))

  defp walk({:tuple, _, [{:atom, _, :layout}, layout]}, from, mods, acc),
    do: walk(layout, from, mods, layouts([layout], from, mods, acc))

  defp walk({:tuple, anno, [{:atom, _, m}, {:atom, _, f}] = pair}, from, mods, acc),
    do: walk(pair, from, mods, literal(acc, :mf, mods, from, {m, f, :any}, line(anno)))

  defp walk({:tuple, anno, [{:atom, _, m}, {:atom, _, f}, args] = elements}, from, mods, acc) do
    arity = if match?({:integer, _, _}, args), do: {:ok, elem(args, 2)}, else: args_arity(args)
    walk(elements, from, mods, mfa(acc, mods, from, {m, f, arity}, line(anno)))
  end

  defp walk({:map, anno, fields}, {_, :__routes__, 0} = from, mods, acc) do
    keys = for {:map_field_assoc, _, {:atom, _, key}, {:atom, _, v}} <- fields, do: {key, v}
    plug = keys[:plug]

    acc =
      if MapSet.member?(mods, plug),
        do: [{:route, from, {inspect(plug), to_string(keys[:plug_opts]), 2}, line(anno)} | acc],
        else: acc

    walk(fields, from, mods, acc)
  end

  defp walk({:atom, anno, value}, from, mods, acc) do
    if MapSet.member?(mods, value),
      do: [{:module, from, inspect(value), line(anno)} | acc],
      else: acc
  end

  defp walk(node, from, mods, acc) when is_tuple(node),
    do: walk(Tuple.to_list(node), from, mods, acc)

  defp walk([head | tail], from, mods, acc),
    do: walk(tail, from, mods, walk(head, from, mods, acc))

  defp walk(_other, _from, _mods, acc), do: acc

  defp call(acc, mods, from, {m, f, arity}, line) do
    if MapSet.member?(mods, m), do: [{:call, from, function(m, f, arity), line} | acc], else: acc
  end

  defp mfa(acc, _mods, _from, {_m, _f, :none}, _line), do: acc

  defp mfa(acc, mods, from, {m, f, {:ok, arity}}, line),
    do: literal(acc, :mfa, mods, from, {m, f, arity}, line)

  defp literal(acc, kind, mods, from, {m, f, arity}, line) do
    if MapSet.member?(mods, m),
      do: [{kind, from, {inspect(m), to_string(f), arity}, line} | acc],
      else: acc
  end

  # `start_child(Sup, Mod, :start_link, [arg])`-style argument lists.
  defp consecutive([{:atom, _, m}, {:atom, _, f}, args | _], from, mods, line, acc),
    do: mfa(acc, mods, from, {m, f, args_arity(args)}, line)

  defp consecutive([_ | rest], from, mods, line, acc),
    do: consecutive(rest, from, mods, line, acc)

  defp consecutive([], _from, _mods, _line, acc), do: acc

  defp layouts(values, from, mods, acc) do
    for {:tuple, anno, [{:atom, _, m}, {:atom, _, f}]} <- values, MapSet.member?(mods, m) do
      {:layout, from, {inspect(m), to_string(f), :any}, line(anno)}
    end ++ acc
  end

  defp convention({Phoenix.Controller, :render}, [_conn, {:atom, _, view} | _], _from, _mods),
    do: [{:render, {"", to_string(view), 1}}]

  # `forward "/path", to: Mod` compiles to a call with the module as a value.
  defp convention({Plug, :forward}, [_conn, _path, {:atom, _, module}, _opts], _from, mods),
    do: for(m <- [module], MapSet.member?(mods, m), do: {:route, {inspect(m), "", 2}})

  defp convention({:logger, :add_handler}, [_id, {:atom, _, module} | _], _from, _mods),
    do: [{:handler, inspect(module)}]

  defp convention({supervisor, function}, args, _from, mods)
       when supervisor in [Supervisor, DynamicSupervisor] and
              function in [:start_link, :init, :start_child] do
    children =
      for {:tuple, _, [{:atom, _, m}, _arg]} <- args,
          MapSet.member?(mods, m),
          do: {:child, inspect(m)}

    [{:supervisor, inspect(supervisor)} | children]
  end

  defp convention({Phoenix.Controller, function}, [_conn, layout], _from, mods)
       when function in [:put_layout, :put_root_layout] do
    # `{Mod, :name}`, or one of them per format: `html: {Mod, :name}`.
    for {:tuple, _, [{:atom, _, m}, {:atom, _, f}]} <- tuples(layout),
        MapSet.member?(mods, m),
        do: {:layout, {inspect(m), to_string(f), :any}}
  end

  defp convention(
         {:erlang, :apply},
         [{:atom, _, m}, {:var, _, _}, {nil, _}],
         {m, :"MACRO-__using__", _},
         _mods
       ),
       do: [{:use_apply, inspect(m)}]

  defp convention(_function, _args, _from, _mods), do: []

  defp tuples({:cons, _, head, tail}), do: tuples(head) ++ tuples(tail)
  defp tuples({:tuple, _, [{:atom, _, _format}, {:tuple, _, _} = layout]}), do: [layout]
  defp tuples(other), do: [other]

  # The length of a literal list; `{:ok, :any}` when only running the code
  # tells; `:none` for a value that cannot be a list.
  defp args_arity({nil, _}), do: {:ok, 0}

  defp args_arity({:cons, _, _, tail}) do
    case args_arity(tail) do
      {:ok, arity} when is_integer(arity) -> {:ok, arity + 1}
      _improper_or_unknown -> {:ok, :any}
    end
  end

  defp args_arity({kind, _, _}) when kind in [:atom, :integer, :float, :tuple, :map, :bin, :char],
    do: :none

  defp args_arity(_expression), do: {:ok, :any}

  defp function(module, name, arity) do
    {name, arity} = name_arity(name, arity)
    {inspect(module), name, arity}
  end

  defp name_arity(name, arity) do
    case to_string(name) do
      "MACRO-" <> macro -> {macro, arity - 1}
      name -> {String.replace(name, ~r/ \(overridable \d+\)$/, ""), arity}
    end
  end

  defp line(anno), do: :erl_anno.line(anno)
end
