defmodule Giulia.Knowledge.CallSites do
  @moduledoc """
  Every call site of a remote function — any module, including Elixir,
  OTP and dependencies — with one argument resolved to its value where
  the source allows.

  Sites are found in the AST, so formatting does not matter: a piped call
  (`x |> :ranch.procs(:connections)`, where the piped value is argument
  0), a call split across lines, a call through an alias (`as:` included)
  or `__MODULE__`, a call on an attribute that holds a module
  (`@m.fun()`), and a capture `&Mod.fun/n`, whose argument is never
  resolved. Whole module bodies are walked, so calls in `test`,
  `setup` and `describe` blocks, in attribute values, and in the guards,
  patterns and default values of a function head are found. Code inside
  `quote` and typespecs are not call sites of the module that contains
  them.

  The argument at the requested position is resolved through literals,
  aliases, `__MODULE__`, module attributes (`@name value` set earlier in
  the module), variables bound earlier in the same function, `test` or
  `setup` block (`name = expr`, latest binding), and tuples and lists of
  those. Anything else is unresolved, with the reason: a function
  parameter or test context, the result of a call, a variable bound by a
  destructuring match, and so on. Unresolved sites are counted, so an
  answer with unresolved arguments is not read as complete.

  Patterns name the module as written in Elixir (`GenServer`,
  `OpcUA.Server`) or Erlang (`:ranch`), then a function and an optional
  arity: `:ranch.procs/2`, `:ranch.procs`, `:ranch.*`. For unqualified
  calls `Mod.*` means the functions `Mod` defines, and in a module that
  imports `Mod` any call that is neither its own function nor Kernel's.
  """

  alias Giulia.AST.Extraction
  alias Giulia.AST.LexicalScope

  @def_types [:def, :defp, :defmacro, :defmacrop, :defguard, :defguardp]
  @kernel_names [Kernel, Kernel.SpecialForms]
                |> Enum.flat_map(&(&1.__info__(:functions) ++ &1.__info__(:macros)))
                |> Enum.map(&elem(&1, 0))
                |> MapSet.new()
  @source_globs ["*.ex", "*.exs", "*.erl"]
  @fresh_scope_calls [:test, :setup, :setup_all]
  @typespec_attrs [:spec, :type, :typep, :opaque, :callback, :macrocallback, :doc, :moduledoc]
  @max_depth 8

  @type pattern :: %{module: String.t(), function: String.t(), arity: non_neg_integer() | nil}

  @doc """
  Parse a comma-separated list of patterns. Returns the patterns, or the
  first one that does not parse.
  """
  @spec parse_patterns(String.t() | nil) :: {:ok, [pattern()]} | {:error, String.t()}
  def parse_patterns(nil), do: {:error, "missing mfa"}

  def parse_patterns(text) do
    text
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce_while({:ok, []}, fn raw, {:ok, acc} ->
      case Regex.run(~r/^(:?[A-Za-z_][\w.]*?)\.([A-Za-z_][\w!?]*|\*)(?:\/(\d+))?$/, raw) do
        [_, mod, fun] ->
          {:cont, {:ok, [%{module: mod, function: fun, arity: nil} | acc]}}

        [_, mod, fun, arity] ->
          {:cont, {:ok, [%{module: mod, function: fun, arity: String.to_integer(arity)} | acc]}}

        nil ->
          {:halt, {:error, "invalid mfa pattern: #{raw}"}}
      end
    end)
    |> case do
      {:ok, []} -> {:error, "missing mfa"}
      {:ok, patterns} -> {:ok, Enum.reverse(patterns)}
      error -> error
    end
  end

  @doc """
  Call sites in an indexed project: every file in its index (`lib/`,
  `test/` and the other scan roots), read from disk. `mfa` is a pattern
  list for `parse_patterns/1`; `arg` the 0-based argument position
  (default 0). `not_scanned` counts, per top-level folder, the Elixir and
  Erlang files Git tracks that are not in the index (`"."` is the project
  folder itself); it is `nil` where Git cannot tell.
  """
  @spec check_project(String.t(), map()) :: {:ok, map()} | {:error, String.t()}
  def check_project(project_path, params) do
    with {:ok, patterns} <- parse_patterns(params["mfa"]),
         {:ok, position} <- position(params["arg"]) do
      sources =
        project_path
        |> Giulia.Context.Store.all_asts()
        |> Map.keys()
        |> Enum.sort()
        |> Enum.flat_map(fn path ->
          case File.read(path) do
            {:ok, source} -> [{path, source}]
            {:error, _} -> []
          end
        end)

      not_scanned = not_scanned(project_path, Enum.map(sources, &elem(&1, 0)))
      result = find(sources, patterns, position)

      {:ok,
       Map.merge(result, %{
         not_scanned: not_scanned,
         notes: result.notes ++ not_scanned_note(not_scanned)
       })}
    end
  end

  # `safe.directory`: the project is often mounted from a host where another
  # user owns it. `core.fsmonitor`: a project's own setting could name a
  # program for Git to run.
  defp not_scanned(project_path, scanned) do
    args =
      ["-c", "safe.directory=*", "-c", "core.fsmonitor=false", "-C", project_path] ++
        ["ls-files", "-z", "--" | @source_globs]

    with git when is_binary(git) <- System.find_executable("git"),
         {output, 0} <- System.cmd(git, args, stderr_to_stdout: true) do
      scanned = MapSet.new(scanned, &Path.relative_to(&1, project_path))

      output
      |> String.split("\0", trim: true)
      |> Enum.reject(&MapSet.member?(scanned, &1))
      |> Enum.frequencies_by(&top_folder/1)
      |> Enum.map(fn {folder, files} -> %{folder: folder, files: files} end)
      |> Enum.sort_by(& &1.folder)
    else
      _ -> nil
    end
  end

  defp top_folder(path) do
    case Path.split(path) do
      [_file] -> "."
      [folder | _] -> folder
    end
  end

  defp not_scanned_note(nil), do: []

  defp not_scanned_note(folders) do
    case Enum.reject(folders, &(&1.folder == ".")) do
      [] ->
        []

      folders ->
        list = Enum.map_join(folders, ", ", &"#{&1.folder}: #{&1.files}")
        ["Calls in source files outside the index are not found (#{list})."]
    end
  end

  defp position(nil), do: {:ok, 0}
  defp position(n) when is_integer(n) and n >= 0, do: {:ok, n}

  defp position(text) when is_binary(text) do
    case Integer.parse(text) do
      {n, ""} when n >= 0 -> {:ok, n}
      _ -> {:error, "invalid arg position: #{text}"}
    end
  end

  defp position(other), do: {:error, "invalid arg position: #{inspect(other)}"}

  @doc """
  Find the call sites matching `patterns` in `{path, source}` files,
  resolving argument `position` (0-based). Each file is parsed in its own
  task. An empty result carries a note naming the call forms that are
  not seen, so a zero is never bare.
  """
  @spec find([{String.t(), String.t()}], [pattern()], non_neg_integer()) :: map()
  def find(sources, patterns, position) do
    results =
      sources
      |> Task.async_stream(&file_sites(&1, patterns, position),
        max_concurrency: System.schedulers_online(),
        timeout: 60_000,
        on_timeout: :kill_task,
        zip_input_on_exit: true
      )
      |> Enum.map(fn
        {:ok, result} -> result
        {:exit, {{path, _}, reason}} -> {:error, path, "analysis failed: #{inspect(reason)}"}
      end)

    {ok, failed} = Enum.split_with(results, &match?({:ok, _}, &1))
    sites = ok |> Enum.flat_map(fn {:ok, s} -> s end) |> Enum.sort_by(&{&1.path, &1.line})
    unresolved = Enum.reject(sites, & &1.argument.resolved)

    %{
      patterns: Enum.map(patterns, &pattern_label/1),
      argument_position: position,
      sites: sites,
      total: length(sites),
      resolved: length(sites) - length(unresolved),
      unresolved: length(unresolved),
      unresolved_by_reason:
        unresolved |> Enum.frequencies_by(&reason_kind(&1.argument.reason)) |> Map.new(),
      files_scanned: length(ok),
      files_skipped: for({:error, path, reason} <- failed, do: %{path: path, reason: reason}),
      notes: zero_note(sites) ++ notes(unresolved, failed)
    }
  end

  defp zero_note([]) do
    [
      "No call sites matched. Matched forms: Mod.fun(...) (aliases and __MODULE__ " <>
        "resolved), and fun(...) inside Mod or where Mod is imported in scope; piped " <>
        "calls and captures (&fun/n) count. Not seen: apply/3 and other dynamic calls, " <>
        "calls generated by macros, and imports injected by use."
    ]
  end

  defp zero_note(_sites), do: []

  defp notes([], []), do: []

  defp notes(unresolved, failed) do
    a =
      if unresolved == [],
        do: [],
        else: [
          "#{length(unresolved)} sites have an argument that could not be resolved: the list of values is not complete."
        ]

    b =
      if failed == [],
        do: [],
        else: [
          "#{length(failed)} files could not be analysed (files_skipped); their sites are missing."
        ]

    a ++ b
  end

  defp reason_kind(reason), do: reason |> String.split(":", parts: 2) |> hd()

  defp pattern_label(%{module: m, function: f, arity: nil}), do: "#{m}.#{f}"
  defp pattern_label(%{module: m, function: f, arity: a}), do: "#{m}.#{f}/#{a}"

  # ----------------------------------------------------------------------------

  defp file_sites({path, source}, patterns, position) do
    case Sourceror.parse_string(source) do
      {:ok, ast} ->
        lines = source |> String.split(["\r\n", "\n"]) |> List.to_tuple()

        env = %{
          scope: LexicalScope.new(),
          attrs: %{},
          vars: %{},
          ctx: :module,
          defs: MapSet.new()
        }

        st = %{patterns: patterns, position: position, sites: [], path: path, lines: lines}
        {_env, st} = walk_seq([ast], env, st)
        {:ok, Enum.reverse(st.sites)}

      {:error, _} ->
        {:error, path, "parse_error"}
    end
  end

  # Statements in order: directives, `@attr value` and `var = expr` extend
  # the environment of the statements after them.
  defp walk_seq(stmts, env, st) do
    Enum.reduce(stmts, {env, st}, fn stmt, {env, st} ->
      cond do
        LexicalScope.directive?(stmt) ->
          {%{env | scope: LexicalScope.apply_directive(stmt, env.scope)}, st}

        match?({:@, _, [{name, _, [_]}]} when name not in @typespec_attrs, stmt) ->
          {:@, _, [{name, _, [value]}]} = stmt
          {%{env | attrs: Map.put(env.attrs, name, {value, env})}, walk(value, env, st)}

        match?({:=, _, [_, _]}, stmt) ->
          {:=, _, [pattern, expr]} = stmt
          {bind(pattern, expr, env), walk(expr, env, st)}

        true ->
          {env, walk(stmt, env, st)}
      end
    end)
  end

  defp walk({:quote, _, _}, _env, st), do: st

  defp walk({:__block__, _, stmts}, env, st) when is_list(stmts) do
    {_env, st} = walk_seq(stmts, env, st)
    st
  end

  defp walk({kind, _, _} = node, env, st) when kind in [:defmodule, :defprotocol, :defimpl] do
    case Extraction.module_frame(node, env.scope.module) do
      {:ok, name, body} ->
        scope = %{env.scope | module: name}
        env = %{env | scope: scope, attrs: %{}, vars: %{}, ctx: :module, defs: defined(body)}
        walk(body, env, st)

      :skip ->
        st
    end
  end

  defp walk({def_type, _, [head | rest]}, env, st) when def_type in @def_types do
    env = %{env | vars: params(head), ctx: :fn}
    walk(rest, env, walk(head_parts(head), env, st))
  end

  defp walk({:@, _, [{attr, _, _}]}, _env, st) when attr in @typespec_attrs, do: st

  # `@name value`: the value is evaluated; `name` is not a call.
  defp walk({:@, _, [{_name, _, args}]}, env, st) when is_list(args), do: walk(args, env, st)
  defp walk({:@, _, _}, _env, st), do: st

  defp walk({:|>, _, [lhs, rhs]}, env, st) do
    st = walk(lhs, env, st)

    case {remote_call(rhs, env), rhs} do
      {{:ok, module, fun, args, meta}, _} ->
        st = maybe_site(st, module, fun, [lhs | args], meta, env, true, lhs, "remote")
        walk(args, env, st)

      {:skip, {name, meta, args}} when is_atom(name) and is_list(args) ->
        st = local_site(st, name, [lhs | args], meta, env, true, lhs)
        walk(args, env, st)

      {:skip, _} ->
        walk(rhs, env, st)
    end
  end

  # `&Mod.fun/n` and `&fun/n` name the function and give it no arguments.
  defp walk({:&, _, [{:/, _, [named, arity]}]} = node, env, st) do
    case {arity_of(arity), named} do
      {n, {{:., _, [_mod, fun]}, _, []}} when is_integer(n) and is_atom(fun) ->
        case remote_call(named, env) do
          {:ok, module, fun, _, meta} ->
            maybe_site(st, module, fun, {:capture, n}, meta, env, false, nil, "capture")

          :skip ->
            st
        end

      {n, {fun, meta, ctx}} when is_integer(n) and is_atom(fun) and is_atom(ctx) ->
        local_site(st, fun, {:capture, n}, meta, env, false, nil)

      _ ->
        walk(elem(node, 2), env, st)
    end
  end

  defp walk({{:., _, [mod, fun]}, _meta, args} = node, env, st)
       when is_atom(fun) and is_list(args) do
    case remote_call(node, env) do
      {:ok, module, fun, args, meta} ->
        st = maybe_site(st, module, fun, args, meta, env, false, nil, "remote")
        walk(args, env, st)

      # Not a call on a module: `Mod.fun(x).field` holds one on the left.
      :skip ->
        walk(args, env, walk(mod, env, st))
    end
  end

  # `test "name", context do ... end`, `setup ... do`: a new function body.
  defp walk({call, _, args}, env, st) when call in @fresh_scope_calls and is_list(args) do
    walk(args, %{env | vars: context_vars(args), ctx: :fn}, st)
  end

  # Unqualified call `fun(...)`: local to the enclosing module or imported.
  defp walk({name, meta, args}, env, st) when is_atom(name) and is_list(args) do
    walk(args, env, local_site(st, name, args, meta, env, false, nil))
  end

  defp walk({head, _meta, args}, env, st) when is_list(args) do
    walk(args, env, walk(head, env, st))
  end

  defp walk({left, right}, env, st), do: walk(right, env, walk(left, env, st))
  defp walk(list, env, st) when is_list(list), do: Enum.reduce(list, st, &walk(&1, env, &2))
  defp walk(_other, _env, st), do: st

  defp remote_call({{:., _, [mod_ast, fun]}, meta, args}, env)
       when is_atom(fun) and is_list(args) do
    case module_name(mod_ast, env) do
      {:ok, module} -> {:ok, module, fun, args, meta}
      :skip -> :skip
    end
  end

  defp remote_call(_node, _env), do: :skip

  # `fun(...)` names `M.fun` when the call is inside `M` (a local call,
  # private functions included) or `M` is imported in scope and admits
  # `fun/arity`. Imports a `use` injects are not seen.
  defp local_site(st, name, args, meta, env, piped?, piped_from) do
    arity = arity(args)

    imported =
      for spec <- env.scope.imports,
          LexicalScope.import_admits?(spec, name, arity),
          do: {spec.module, "imported"}

    candidates = [{env.scope.module, "local"} | imported]

    matching =
      Enum.find(candidates, fn {module, form} ->
        is_binary(module) and
          Enum.any?(st.patterns, &matches?(&1, module, name, arity)) and
          (named?(st.patterns, module, name) or function_of?(form, name, env))
      end)

    case matching do
      {module, form} ->
        form = if match?({:capture, _}, args), do: "capture", else: form
        maybe_site(st, module, name, args, meta, env, piped?, piped_from, form)

      nil ->
        st
    end
  end

  defp named?(patterns, module, name) do
    Enum.any?(patterns, &(&1.module == module and &1.function == Atom.to_string(name)))
  end

  # `Mod.*` matches any name, and in the AST operators and syntax are calls.
  defp function_of?("local", name, env), do: MapSet.member?(env.defs, name)

  defp function_of?("imported", name, env) do
    not MapSet.member?(env.defs, name) and not MapSet.member?(@kernel_names, name) and
      name |> Atom.to_string() |> String.match?(~r/^[a-z_]\w*[?!]?$/u)
  end

  defp arity({:capture, arity}), do: arity
  defp arity(args), do: length(args)

  defp arity_of({:__block__, _, [arity]}), do: arity
  defp arity_of(arity), do: arity

  defp maybe_site(st, module, fun, args, meta, env, piped?, piped_from, form) do
    arity = arity(args)

    if Enum.any?(st.patterns, &matches?(&1, module, fun, arity)) do
      line = Keyword.get(meta, :line, 0)
      start_line = if piped_from, do: min(first_line(piped_from, line), line), else: line
      end_line = get_in(meta, [:closing, :line]) || line

      argument = argument_at(args, st.position, env)

      site = %{
        path: st.path,
        line: line,
        start_line: start_line,
        end_line: max(end_line, line),
        call: "#{module}.#{fun}/#{arity}",
        module: env.scope.module,
        form: form,
        piped: piped?,
        argument: argument,
        text: text(st.lines, start_line, max(end_line, line))
      }

      %{st | sites: [site | st.sites]}
    else
      st
    end
  end

  defp argument_at({:capture, _arity}, _position, _env),
    do: %{resolved: false, reason: "capture: the function is passed, not called"}

  defp argument_at(args, position, env) do
    case Enum.at(args, position) do
      nil -> %{resolved: false, reason: "absent: the call has #{length(args)} arguments"}
      ast -> argument(resolve(ast, env, 0))
    end
  end

  defp argument({:ok, value, via}), do: %{resolved: true, value: value, via: Enum.uniq(via)}
  defp argument({:unresolved, reason}), do: %{resolved: false, reason: reason}

  defp matches?(%{module: m, function: f, arity: a}, module, fun, arity) do
    m == module and (f == "*" or f == Atom.to_string(fun)) and (a == nil or a == arity)
  end

  # ----------------------------------------------------------------------------
  # Argument resolution

  defp resolve(_ast, _env, depth) when depth > @max_depth,
    do: {:unresolved, "too_deep: resolution exceeded #{@max_depth} steps"}

  defp resolve({:__block__, _, [value]}, env, depth), do: resolve(value, env, depth)

  defp resolve(value, _env, _depth) when is_atom(value) or is_number(value) or is_binary(value),
    do: {:ok, inspect(value), ["literal"]}

  defp resolve({:__aliases__, _, _} = ast, env, _depth) do
    case module_name(ast, env) do
      {:ok, name} -> {:ok, name, ["alias"]}
      :skip -> {:unresolved, "dynamic_alias: #{source(ast)}"}
    end
  end

  defp resolve({:__MODULE__, _, ctx}, env, _depth) when is_atom(ctx) do
    if env.scope.module,
      do: {:ok, env.scope.module, ["__MODULE__"]},
      else: {:unresolved, "no_module: __MODULE__ outside a module"}
  end

  defp resolve({:@, _, [{name, _, ctx}]}, env, depth) when is_atom(name) and is_atom(ctx) do
    case Map.fetch(env.attrs, name) do
      {:ok, {value, attr_env}} -> with_via(resolve(value, attr_env, depth + 1), "@#{name}")
      :error -> {:unresolved, "attribute: @#{name} is not set earlier in the module"}
    end
  end

  defp resolve({name, _, ctx}, env, depth) when is_atom(name) and is_atom(ctx) do
    case Map.get(env.vars, name) do
      {:bound, expr, bind_env} -> with_via(resolve(expr, bind_env, depth + 1), "variable #{name}")
      {:unresolved, reason} -> {:unresolved, reason}
      nil -> {:unresolved, "unbound: variable #{name} has no binding in scope"}
    end
  end

  defp resolve({:{}, _, elems}, env, depth) when is_list(elems),
    do: resolve_all(elems, env, depth, "{", "}")

  defp resolve({a, b}, env, depth), do: resolve_all([a, b], env, depth, "{", "}")
  defp resolve(list, env, depth) when is_list(list), do: resolve_all(list, env, depth, "[", "]")

  defp resolve(ast, _env, _depth), do: {:unresolved, "expression: #{source(ast)}"}

  defp resolve_all(elems, env, depth, open, close) do
    Enum.reduce_while(elems, {:ok, [], []}, fn elem, {:ok, values, via} ->
      case resolve(elem, env, depth + 1) do
        {:ok, v, more} -> {:cont, {:ok, values ++ [v], via ++ more}}
        unresolved -> {:halt, unresolved}
      end
    end)
    |> case do
      {:ok, values, via} -> {:ok, open <> Enum.join(values, ", ") <> close, via}
      unresolved -> unresolved
    end
  end

  defp with_via({:ok, value, via}, step), do: {:ok, value, [step | via]}
  defp with_via(unresolved, _step), do: unresolved

  # ----------------------------------------------------------------------------
  # Bindings

  defp bind({name, _, ctx}, expr, env) when is_atom(name) and is_atom(ctx) and name != :_ do
    %{env | vars: Map.put(env.vars, name, {:bound, expr, env})}
  end

  defp bind(pattern, _expr, env) do
    names = pattern_vars(pattern)
    reason = fn n -> {:unresolved, "destructured: variable #{n} is bound by a pattern match"} end
    %{env | vars: Enum.reduce(names, env.vars, &Map.put(&2, &1, reason.(&1)))}
  end

  defp params({:when, _, [call | _]}), do: params(call)

  defp params({_name, _, args}) when is_list(args) do
    args
    |> pattern_vars()
    |> Map.new(&{&1, {:unresolved, "parameter: #{&1} is a function parameter"}})
  end

  defp params(_head), do: %{}

  # What a function head evaluates: its patterns, default values and guards,
  # without the name it defines.
  defp head_parts({:when, _, [call | guards]}), do: [head_parts(call) | guards]
  defp head_parts({_name, _, args}) when is_list(args), do: args
  defp head_parts(_head), do: []

  # The names of the functions and macros a module body defines.
  defp defined(body) do
    {_body, names} =
      Macro.prewalk(body, [], fn
        {:defmodule, _, _}, acc ->
          {nil, acc}

        {:quote, _, _}, acc ->
          {nil, acc}

        {type, _, [head | _]} = node, acc when type in @def_types or type == :defdelegate ->
          {node, [def_name(head) | acc]}

        node, acc ->
          {node, acc}
      end)

    MapSet.new(names)
  end

  defp def_name({:when, _, [call | _]}), do: def_name(call)
  defp def_name({name, _, _}) when is_atom(name), do: name
  defp def_name(_head), do: nil

  defp context_vars(args) do
    args
    |> Enum.reject(&is_list/1)
    |> pattern_vars()
    |> Map.new(&{&1, {:unresolved, "parameter: #{&1} comes from the test context"}})
  end

  defp pattern_vars(ast) do
    {_ast, names} =
      Macro.prewalk(ast, [], fn
        {:^, _, _}, acc ->
          {:pinned, acc}

        {name, _, ctx} = node, acc
        when is_atom(name) and is_atom(ctx) and name not in [:_, :__MODULE__] ->
          if String.starts_with?(Atom.to_string(name), "_"),
            do: {node, acc},
            else: {node, [name | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.uniq(names)
  end

  # ----------------------------------------------------------------------------

  defp module_name({:__aliases__, _, parts}, env) when is_list(parts) do
    if Enum.all?(parts, &(is_atom(&1) or match?({:__MODULE__, _, _}, &1))) do
      name =
        parts
        |> Enum.map(fn
          {:__MODULE__, _, _} -> "__MODULE__"
          part -> Atom.to_string(part)
        end)
        |> Enum.join(".")

      {:ok, LexicalScope.expand(name, env.scope)}
    else
      :skip
    end
  end

  defp module_name({:__MODULE__, _, _}, %{scope: %{module: m}}) when is_binary(m), do: {:ok, m}

  # `@m` set earlier in the module to a module's name.
  defp module_name({:@, _, [{name, _, ctx}]}, env) when is_atom(name) and is_atom(ctx) do
    case env.attrs do
      %{^name => {value, value_env}} -> module_name(value, value_env)
      _ -> :skip
    end
  end

  defp module_name({:__block__, _, [atom]}, env) when is_atom(atom), do: module_name(atom, env)

  defp module_name(atom, _env) when is_atom(atom) and atom not in [nil, true, false] do
    case Atom.to_string(atom) do
      "Elixir." <> name -> {:ok, name}
      name -> {:ok, ":" <> name}
    end
  end

  defp module_name(_ast, _env), do: :skip

  defp first_line(ast, default) do
    {_ast, line} =
      Macro.prewalk(ast, default, fn
        {_, meta, _} = node, acc when is_list(meta) ->
          case Keyword.get(meta, :line) do
            l when is_integer(l) and l < acc -> {node, l}
            _ -> {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    line
  end

  defp text(lines, from, to) when from > 0 and to <= tuple_size(lines) do
    from..to
    |> Enum.map(&String.trim(elem(lines, &1 - 1)))
    |> Enum.join(" ")
  end

  defp text(_lines, _from, _to), do: ""

  defp source(ast) do
    ast |> Sourceror.to_string() |> String.replace(~r/\s+/, " ") |> String.slice(0, 80)
  rescue
    _ -> "unprintable"
  end
end
