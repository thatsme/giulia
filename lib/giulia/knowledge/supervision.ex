defmodule Giulia.Knowledge.Supervision do
  @moduledoc """
  Supervision topology extraction — pure AST analysis.

  Backs Builder Pass 12. Parses `Supervisor.start_link/2`, `Supervisor.init/2`
  and `DynamicSupervisor.start_link/2` call sites into supervisor declarations
  with their child lists, so the knowledge graph can carry `{:supervises, ...}`
  edges.

  Supervisors written against the Erlang behaviour (`@behaviour :supervisor`,
  or `use Supervisor` with a hand-built return) declare their tree as the
  `{:ok, {flags, child_specs}}` that `init/1` returns; that tuple is read
  with the same bounded resolution. Flags may be a map (`%{strategy: ...}`,
  strategy defaulting to `one_for_one`) or the legacy
  `{strategy, intensity, period}` tuple.

  ## Identity

  Supervision identity is not module identity. In a typical OTP app the root
  supervisor is a *registered name* (`Giulia.Supervisor`) with no `defmodule`
  anywhere, several children are external modules (`Registry`, `Bandit`), and
  two `{DynamicSupervisor, name: X}` declarations share one module. One rule
  covers every endpoint:

      process key = name_option || module

  ## Bounded binding resolution

  Child lists are rarely literal arguments — the common idiom builds tiers in
  separate variables and concatenates them. Resolution is deliberately bounded
  to single-assignment variables, literal lists, `++` chains and `if`/`case`
  branches, all within the enclosing function, plus `Enum.concat/2`,
  `[child | list]` and `Enum.map(list, &helper/1)`. Anything else (function
  calls, comprehensions, config-driven lists) yields `children_unresolved: true`.

  A child spec may be built by a function of the same module, when that function
  has one clause and is one expression (`worker(Mod, args)`), or takes a spec and
  returns it changed with `Map.put/3` and the like. `Mod.child_spec(args)` is a
  child of module `Mod`. Names resolve through the file's aliases.

  An entry of the list that cannot be read also sets `children_unresolved: true`,
  beside the children that were read: a partial child list presented as complete
  would become a false negative in every downstream check that reasons over this
  tree.

  ## Union per registered name

  One registered name may be started from several call sites — an app that
  starts an empty tree in client mode and a full tree in daemon mode uses the
  same name for both. Children are therefore unioned per key across all call
  sites, never taken from the first match. A child absent from some branch is
  flagged `conditional: true`.
  """

  alias Giulia.AST.LexicalScope
  alias Giulia.AST.SourceTree

  # Recursion bound, not a modelling limit: it exists to stop runaway descent on
  # pathological input, so it must clear realistic nesting comfortably. The
  # tiered-children idiom alone reaches depth 9 — `children` → `if` → else
  # branch → `all_children ++ [extra]` → a five-variable `++` chain → each
  # tier's own `if`. A tight bound silently returns `children_unresolved: true`
  # for ordinary code, which is exactly the false negative this pass exists to
  # avoid.
  @max_binding_depth 32

  @type child :: %{
          key: String.t(),
          module: String.t() | nil,
          restart: :permanent | :transient | :temporary | :unknown,
          order: non_neg_integer(),
          conditional: boolean()
        }

  @type supervisor_decl :: %{
          key: String.t(),
          module: String.t() | nil,
          registered_name: String.t() | nil,
          dynamic: boolean(),
          strategy: String.t() | nil,
          children: [child()],
          children_unresolved: boolean()
        }

  @doc """
  Extract supervisor declarations from parsed project sources.

  Takes `%{file_path => ast_data_map}` as handed to `Builder.build_graph/1`.
  Returns one declaration per distinct process key, with children unioned
  across every call site that starts that key.
  """
  @spec extract(%{String.t() => map()}) :: [supervisor_decl()]
  def extract(ast_data) do
    ast_data
    |> Enum.flat_map(fn {path, data} -> extract_from_file(path, data) end)
    |> Enum.reject(&is_nil(&1.key))
    |> merge_by_key()
  end

  @doc """
  Build the supervision tree from extraction declarations.

  This is what the endpoint serves, not a tree read from the graph: the graph cannot carry
  supervision metadata: Pass 12 must never re-label an existing vertex (exact-
  equality filters would drop it), so any supervisor whose key collides with a
  vertex an earlier pass already created silently loses its `:supervisor` label
  and every flag with it.

  Plausible is the case that proved it. `Plausible.Supervisor` is not a
  `defmodule` — it appears exactly once, as a `name:` option — yet a vertex for
  it already existed by the time Pass 12 ran, so it could not be labelled and
  the entire tree reported `supervisor_count: 0, roots: []`. Reading the graph
  meant the answer depended on whether an unrelated pass had happened to mint
  the same key first.

  Declarations carry `strategy`, `dynamic`, `children_unresolved` and
  `registered_name` directly, with no label system in the way. Cost is
  re-parsing at request time — the same trade `Knowledge.Otp` already makes.
  Pass 12's graph edges remain, for consumers that want supervision as graph
  structure (blast radius, traversal).
  """
  @spec tree_from_declarations([supervisor_decl()]) :: map()
  def tree_from_declarations(declarations) do
    by_key = Map.new(declarations, &{&1.key, &1})

    child_keys =
      declarations
      |> Enum.flat_map(fn decl -> Enum.map(decl.children, & &1.key) end)
      |> MapSet.new()

    roots =
      declarations
      |> Enum.map(& &1.key)
      |> Enum.reject(&MapSet.member?(child_keys, &1))
      |> Enum.sort()

    edges =
      Enum.flat_map(declarations, fn decl ->
        Enum.map(decl.children, fn child ->
          %{
            from: decl.key,
            to: child.key,
            restart: child.restart,
            order: child.order,
            strategy: decl.strategy,
            conditional: child.conditional
          }
        end)
      end)

    %{
      roots: Enum.map(roots, &decl_node(&1, by_key, MapSet.new())),
      edges: Enum.sort_by(edges, &{&1.from, &1.order}),
      supervisor_count: length(declarations),
      supervised_count: MapSet.size(child_keys)
    }
  end

  defp decl_node(key, by_key, visited) do
    cond do
      MapSet.member?(visited, key) ->
        %{key: key, children: [], cycle: true}

      true ->
        visited = MapSet.put(visited, key)
        decl = Map.get(by_key, key)

        children =
          case decl do
            nil ->
              []

            %{children: cs} ->
              cs
              |> Enum.sort_by(& &1.order)
              |> Enum.map(fn child ->
                child.key
                |> decl_node(by_key, visited)
                |> Map.merge(%{
                  restart: child.restart,
                  order: child.order,
                  conditional: child.conditional
                })
              end)
          end

        node = %{key: key, children: children}

        node =
          if decl && decl.dynamic, do: Map.put(node, :dynamic, true), else: node

        # Surfaced only when true, so a consumer never has to distinguish
        # "resolved and empty" from "flag absent".
        if decl && decl.children_unresolved do
          Map.put(node, :children_unresolved, true)
        else
          node
        end
    end
  end

  defp extract_from_file(path, data) do
    # `Code.string_to_quoted/1`, not `Sourceror.parse_string/1`: Sourceror
    # returns a formatter-style AST that wraps every literal and keyword key in
    # a `{:__block__, meta, [literal]}` node to preserve formatting. Pass 6 is
    # unaffected because it only matches `__aliases__`, but this pass reads
    # keyword options, atom strategies and list literals throughout — the
    # standard AST keeps those as plain terms.
    with {:ok, source} <- SourceTree.source(path, data),
         {:ok, ast} <- Code.string_to_quoted(source) do
      ast = expand_names(ast, LexicalScope.new())
      functions = function_bodies(ast)
      helpers = helpers_by_module(functions)

      call_site_declarations =
        Enum.flat_map(functions, fn {module, _head, body} ->
          declarations_in_body(body, module, Map.get(helpers, module, %{}))
        end)

      call_site_declarations ++ init_return_declarations(ast, helpers)
    else
      _ -> []
    end
  end

  # Module names written in full: aliases, `__MODULE__` and the names of nested
  # modules. A directive holds for the statements after it.
  defp expand_names({:__block__, meta, statements}, scope) do
    {statements, _scope} =
      Enum.map_reduce(statements, scope, fn statement, scope ->
        if LexicalScope.directive?(statement) do
          {statement, LexicalScope.apply_directive(statement, scope)}
        else
          {expand_names(statement, scope), LexicalScope.alias_nested_module(statement, scope)}
        end
      end)

    {:__block__, meta, statements}
  end

  defp expand_names({:defmodule, meta, [{:__aliases__, _, _} = name, body]}, scope) do
    full = [scope.module, render_module(name)] |> Enum.reject(&is_nil/1) |> Enum.join(".")
    {:defmodule, meta, [module_ast(full), expand_names(body, %{scope | module: full})]}
  end

  defp expand_names({:quote, _meta, _args} = node, _scope), do: node

  defp expand_names({:__MODULE__, _meta, ctx}, %{module: module})
       when is_atom(ctx) and is_binary(module),
       do: module_ast(module)

  defp expand_names({:__aliases__, _meta, [first | rest]} = node, scope) do
    own? = match?({:__MODULE__, _, _}, first)

    if Enum.all?(rest, &is_atom/1) and (own? or is_atom(first)) do
      first = if own?, do: :__MODULE__, else: first
      [first | rest] |> Enum.join(".") |> LexicalScope.expand(scope) |> module_ast()
    else
      node
    end
  end

  defp expand_names({form, meta, args}, scope),
    do: {expand_names(form, scope), meta, expand_names(args, scope)}

  defp expand_names({left, right}, scope),
    do: {expand_names(left, scope), expand_names(right, scope)}

  defp expand_names(list, scope) when is_list(list), do: Enum.map(list, &expand_names(&1, scope))
  defp expand_names(other, _scope), do: other

  # Every segment comes from the parsed source, so its atom exists.
  defp module_ast(name),
    do: {:__aliases__, [], name |> String.split(".") |> Enum.map(&String.to_existing_atom/1)}

  # Every `def`/`defp` head and body in the file, with its innermost enclosing
  # module. Binding resolution never crosses one of these boundaries — that is
  # the whole point of the bound.
  #
  # The module is not decoration: an anonymous `Supervisor.start_link(children,
  # strategy: :one_for_one)` has no `name:` option, and the enclosing module is
  # then its only identity. Falling back to a constant instead would collide
  # every unnamed supervisor in a project onto one fabricated vertex.
  defp function_bodies(ast) do
    {_ast, {_stack, bodies}} =
      Macro.traverse(
        ast,
        {[], []},
        fn
          {:defmodule, _meta, [alias_ast | _rest]} = node, {stack, acc} ->
            {node, {[render_module(alias_ast) | stack], acc}}

          {def_kind, _meta, [head, body_kw]} = node, {stack, acc}
          when def_kind in [:def, :defp] and is_list(body_kw) ->
            case Keyword.fetch(body_kw, :do) do
              {:ok, body} -> {node, {stack, [{List.first(stack), head, body} | acc]}}
              :error -> {node, {stack, acc}}
            end

          node, state ->
            {node, state}
        end,
        fn
          {:defmodule, _meta, _args} = node, {[_popped | rest], acc} -> {node, {rest, acc}}
          node, state -> {node, state}
        end
      )

    bodies
  end

  # The functions a module's child specs may go through, under
  # `{:function, name, arity}`, beside the variables of a body: one clause, no
  # choice to make.
  defp helpers_by_module(functions) do
    functions
    |> Enum.group_by(&elem(&1, 0), fn {_module, head, body} -> helper(head, body) end)
    |> Map.new(fn {module, helpers} ->
      single =
        helpers
        |> Enum.reject(&is_nil/1)
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Enum.flat_map(fn
          {key, [helper]} -> [{key, helper}]
          {_key, _clauses} -> []
        end)

      {module, Map.new(single)}
    end)
  end

  defp helper({:when, _meta, [head | _guards]}, body), do: helper(head, body)

  defp helper({name, _meta, ctx}, body) when is_atom(name) and is_atom(ctx),
    do: {{:function, name, 0}, {[], body}}

  defp helper({name, _meta, params}, body) when is_atom(name) and is_list(params),
    do: {{:function, name, length(params)}, {params, body}}

  defp helper(_head, _body), do: nil

  # ============================================================================
  # Call-site discovery
  # ============================================================================

  defp declarations_in_body(body, module, helpers) do
    bindings = Map.merge(collect_bindings(body), helpers)

    {_ast, calls} =
      Macro.prewalk(body, [], fn
        {{:., _, [{:__aliases__, _, [mod]}, fun]}, _meta, [children_expr, opts_expr]} = node, acc
        when mod in [:Supervisor, :DynamicSupervisor] and fun in [:start_link, :init] ->
          {node, [{mod, children_expr, opts_expr} | acc]}

        # `DynamicSupervisor.start_link(opts)` — no child list by definition.
        {{:., _, [{:__aliases__, _, [:DynamicSupervisor]}, fun]}, _meta, [opts_expr]} = node, acc
        when fun in [:start_link, :init] ->
          {node, [{:DynamicSupervisor, [], opts_expr} | acc]}

        node, acc ->
          {node, acc}
      end)

    declarations =
      Enum.map(calls, fn {mod, children_expr, opts_expr} ->
        build_declaration(mod, children_expr, opts_expr, bindings, module)
      end)

    declarations ++ Enum.flat_map(declarations, &dynamic_children_as_declarations/1)
  end

  # ============================================================================
  # init/1 return discovery (Erlang `:supervisor` behaviour)
  # ============================================================================

  # One declaration per `{:ok, {flags, children}}` returned from `init/1` of a
  # module that declares the supervisor behaviour. Only the module's own
  # top-level statements are read for the behaviour and `init/1`; nested
  # modules are visited as modules in their own right.
  defp init_return_declarations(ast, helpers) do
    {_ast, modules} =
      Macro.prewalk(ast, [], fn
        {:defmodule, _meta, [alias_ast, [do: body]]} = node, acc ->
          {node, [{render_module(alias_ast), top_level_statements(body)} | acc]}

        node, acc ->
          {node, acc}
      end)

    modules
    |> Enum.filter(fn {module, statements} ->
      module != nil and Enum.any?(statements, &supervisor_behaviour?/1)
    end)
    |> Enum.flat_map(fn {module, statements} ->
      statements
      |> Enum.flat_map(&init_body/1)
      |> Enum.flat_map(&declarations_from_init(&1, module, Map.get(helpers, module, %{})))
    end)
  end

  defp top_level_statements({:__block__, _meta, statements}), do: statements
  defp top_level_statements(statement), do: [statement]

  defp supervisor_behaviour?({:@, _, [{:behaviour, _, [:supervisor]}]}), do: true
  defp supervisor_behaviour?({:use, _, [{:__aliases__, _, [:Supervisor]} | _]}), do: true
  defp supervisor_behaviour?(_statement), do: false

  defp init_body({:def, _, [{:when, _, [{:init, _, [_arg]}, _guard]}, [do: body]]}), do: [body]
  defp init_body({:def, _, [{:init, _, [_arg]}, [do: body]]}), do: [body]
  defp init_body(_statement), do: []

  # Only values `init/1` returns are read — its last expression, through
  # `if`/`case` branches — so an `{:ok, {a, b}}` pattern elsewhere in the
  # body is never mistaken for a supervisor spec.
  defp declarations_from_init(body, module, helpers) do
    bindings = Map.merge(collect_bindings(body), helpers)

    body
    |> returned_expressions()
    |> Enum.flat_map(fn
      {:ok, sup_spec} -> [resolve_expr(sup_spec, bindings, 0)]
      _other -> []
    end)
    |> Enum.flat_map(fn
      {flags_expr, children_expr} ->
        [init_return_declaration(flags_expr, children_expr, bindings, module)]

      _other ->
        []
    end)
  end

  defp returned_expressions({:__block__, _meta, [_ | _] = statements}),
    do: returned_expressions(List.last(statements))

  defp returned_expressions({:if, _meta, [_cond, branches]}) when is_list(branches) do
    Enum.flat_map([Keyword.get(branches, :do), Keyword.get(branches, :else)], &returned_expressions/1)
  end

  defp returned_expressions({:case, _meta, [_subject, [do: clauses]]}) when is_list(clauses) do
    Enum.flat_map(clauses, fn
      {:->, _, [_pattern, clause_body]} -> returned_expressions(clause_body)
      _other -> []
    end)
  end

  defp returned_expressions(expression), do: [expression]

  defp init_return_declaration(flags_expr, children_expr, bindings, module) do
    {children, unresolved?} = read_children(children_expr, bindings)

    %{
      key: module,
      module: module,
      registered_name: nil,
      dynamic: false,
      strategy: flags_expr |> resolve_expr(bindings, 0) |> flags_strategy(),
      children: children,
      children_unresolved: unresolved?
    }
  end

  # Map flags default to `one_for_one`, as in the Erlang supervisor.
  defp flags_strategy({:%{}, _meta, pairs}) do
    pairs |> keyword_value(:strategy) |> render_atom() || "one_for_one"
  end

  defp flags_strategy({:{}, _meta, [strategy, _intensity, _period]}), do: render_atom(strategy)
  defp flags_strategy(_other), do: nil

  # A `{DynamicSupervisor, name: X}` child spec declares a supervisor in its own
  # right: X supervises runtime-started children that static analysis cannot
  # see. Emit it so the vertex exists and is flagged, rather than leaving a
  # tree node that silently looks childless-by-omission.
  defp dynamic_children_as_declarations(%{children: children}) do
    children
    |> Enum.filter(&(&1.module == "DynamicSupervisor"))
    |> Enum.map(fn child ->
      %{
        key: child.key,
        module: "DynamicSupervisor",
        registered_name: child.key,
        dynamic: true,
        strategy: nil,
        children: [],
        children_unresolved: false
      }
    end)
  end

  defp build_declaration(mod, children_expr, opts_expr, bindings, module) do
    opts = resolve_expr(opts_expr, bindings, 0)
    dynamic? = mod == :DynamicSupervisor

    name = opts |> keyword_value(:name) |> render_name(module)
    strategy = opts |> keyword_value(:strategy) |> render_atom()

    {children, unresolved?} =
      if dynamic? do
        # DynamicSupervisor children are started at runtime via start_child/2.
        # Absent children are correct here, not an unresolved list.
        {[], false}
      else
        read_children(children_expr, bindings)
      end

    %{
      key: name || module,
      module: module,
      registered_name: name,
      dynamic: dynamic?,
      strategy: strategy,
      children: children,
      children_unresolved: unresolved?
    }
  end

  # ============================================================================
  # Bounded binding resolution
  # ============================================================================

  # Single-assignment bindings in this body: `var = rhs`. A variable assigned
  # more than once is dropped entirely rather than guessed at.
  defp collect_bindings(body) do
    {_ast, pairs} =
      Macro.prewalk(body, [], fn
        {:=, _meta, [{var, _, ctx}, rhs]} = node, acc when is_atom(var) and is_atom(ctx) ->
          {node, [{var, rhs} | acc]}

        node, acc ->
          {node, acc}
      end)

    pairs
    |> Enum.group_by(fn {var, _} -> var end, fn {_, rhs} -> rhs end)
    |> Enum.flat_map(fn
      {var, [rhs]} -> [{var, rhs}]
      {_var, _many} -> []
    end)
    |> Map.new()
  end

  # Resolve an expression to a plain value where the bound rules allow it.
  # Returns `:unresolved` for anything outside them.
  defp resolve_expr(_expr, _bindings, depth) when depth > @max_binding_depth, do: :unresolved

  # `__MODULE__` parses as `{:__MODULE__, meta, ctx}`, which matches the
  # variable clause below — `:__MODULE__` is an atom and so is the context. It
  # would then resolve to no binding and return the `:unresolved` sentinel,
  # which `render_name/2` faithfully rendered as a process named
  # `":unresolved"`. Since `name: __MODULE__` is the most common supervisor
  # naming idiom in Elixir, that fabricated a root for most real applications.
  # Pass it through intact so the caller, which knows the enclosing module, can
  # resolve it.
  defp resolve_expr({:__MODULE__, _meta, ctx} = ast, _bindings, _depth) when is_atom(ctx), do: ast

  defp resolve_expr({var, _meta, ctx}, bindings, depth) when is_atom(var) and is_atom(ctx) do
    case Map.fetch(bindings, var) do
      {:ok, rhs} -> resolve_expr(rhs, bindings, depth + 1)
      :error -> :unresolved
    end
  end

  defp resolve_expr(list, bindings, depth) when is_list(list) do
    Enum.map(list, fn
      {k, v} when is_atom(k) -> {k, resolve_expr(v, bindings, depth + 1)}
      other -> other
    end)
  end

  defp resolve_expr(other, _bindings, _depth), do: other

  # The children of a list expression. An entry that cannot be read leaves the
  # list unresolved: the supervisor has a child that is not shown.
  defp read_children(expr, bindings) do
    {specs, unresolved?} = resolve_children(expr, bindings)

    children =
      specs
      |> Enum.with_index()
      |> Enum.map(fn {{spec, conditional?}, order} ->
        spec |> resolve_spec(bindings, 0) |> child_from_spec(order, conditional?)
      end)

    {Enum.reject(children, &is_nil/1), unresolved? or Enum.any?(children, &is_nil/1)}
  end

  # A child spec behind a variable, a function of the module or `child_spec`.
  # What cannot be followed is returned as it is.
  defp resolve_spec(spec, _bindings, depth) when depth > @max_binding_depth, do: spec

  defp resolve_spec(
         {{:., _, [{:__aliases__, _, [:Supervisor]}, :child_spec]} = fun, meta,
          [inner, overrides]},
         bindings,
         depth
       ),
       do: {fun, meta, [resolve_spec(inner, bindings, depth + 1), overrides]}

  defp resolve_spec({{:., _, [{:__aliases__, _, _} = mod, :child_spec]}, _meta, args}, _, _)
       when length(args) < 2,
       do: {mod, List.first(args) || []}

  defp resolve_spec({var, _meta, ctx} = spec, bindings, depth)
       when is_atom(var) and is_atom(ctx) do
    case Map.fetch(bindings, var) do
      {:ok, rhs} -> resolve_spec(rhs, bindings, depth + 1)
      :error -> spec
    end
  end

  defp resolve_spec({name, _meta, args} = spec, bindings, depth)
       when is_atom(name) and is_list(args) do
    with {:ok, {params, body}} <- Map.fetch(bindings, {:function, name, length(args)}),
         {:ok, spec} <- apply_helper(params, body, args) do
      resolve_spec(spec, bindings, depth + 1)
    else
      _ -> spec
    end
  end

  defp resolve_spec(spec, _bindings, _depth), do: spec

  # The spec a helper returns: its argument, when it only adds to it, or its one
  # expression with the arguments in place of the parameters.
  defp apply_helper(params, body, args) do
    names = Enum.map(params, &param_name/1)

    cond do
      match?([name] when is_atom(name) and name != nil, names) and adds_to?(body, hd(names)) and
          not mentions?(body, :restart) ->
        {:ok, hd(args)}

      Enum.all?(params, &variable?/1) and not match?({:__block__, _, _}, body) ->
        values = Map.new(Enum.zip(names, args))

        {:ok,
         Macro.postwalk(body, fn
           {var, _, ctx} = node when is_atom(var) and is_atom(ctx) -> Map.get(values, var, node)
           node -> node
         end)}

      true ->
        :error
    end
  end

  defp variable?({name, _meta, ctx}), do: is_atom(name) and is_atom(ctx)
  defp variable?(_param), do: false

  # `spec` or `%{id: id} = spec`.
  defp param_name({:=, _meta, [left, right]}), do: param_name(right) || param_name(left)
  defp param_name({name, _meta, ctx}) when is_atom(name) and is_atom(ctx), do: name
  defp param_name(_param), do: nil

  defp adds_to?({name, _meta, ctx}, name) when is_atom(ctx), do: true
  defp adds_to?({:%{}, _meta, [{:|, _, [spec, _changes]}]}, name), do: adds_to?(spec, name)

  defp adds_to?({:|>, _meta, [spec, {fun, meta, args}]}, name) when is_list(args),
    do: adds_to?({fun, meta, [spec | args]}, name)

  defp adds_to?({{:., _, [{:__aliases__, _, [mod]}, fun]}, _meta, [spec | _]}, name)
       when {mod, fun} in [
              {:Map, :put},
              {:Map, :put_new},
              {:Map, :merge},
              {:Supervisor, :child_spec}
            ],
       do: adds_to?(spec, name)

  defp adds_to?(_body, _name), do: false

  defp mentions?(body, atom) do
    {_body, found?} = Macro.prewalk(body, false, &{&1, &2 or &1 == atom})
    found?
  end

  # Resolve a child-list expression into ordered child specs.
  # `{children, unresolved?}` — unresolved? true means the list is not complete.
  defp resolve_children(expr, bindings), do: do_resolve_children(expr, bindings, 0)

  defp do_resolve_children(_expr, _bindings, depth) when depth > @max_binding_depth,
    do: {[], true}

  # Literal list — the base case.
  defp do_resolve_children(list, bindings, depth) when is_list(list) do
    case List.last(list) do
      # `[a, b | rest]`
      {:|, _meta, [head, tail]} ->
        {rest, unresolved?} = do_resolve_children(tail, bindings, depth + 1)
        first = Enum.drop(list, -1) ++ [head]
        {Enum.map(first, &{&1, false}) ++ rest, unresolved?}

      _ ->
        {Enum.map(list, &{&1, false}), false}
    end
  end

  # `list |> Enum.map(f)`
  defp do_resolve_children({:|>, _meta, [left, {fun, meta, args}]}, bindings, depth)
       when is_list(args),
       do: do_resolve_children({fun, meta, [left | args]}, bindings, depth + 1)

  defp do_resolve_children(
         {{:., _, [{:__aliases__, _, [:Enum]}, :concat]}, meta, [left, right]},
         bindings,
         depth
       ),
       do: do_resolve_children({:++, meta, [left, right]}, bindings, depth)

  # `Enum.map(list, &helper/1)`: each entry goes through the helper.
  defp do_resolve_children(
         {{:., _, [{:__aliases__, _, [:Enum]}, :map]}, _meta, [list, mapper]},
         bindings,
         depth
       ) do
    case mapper do
      {:&, _, [{:/, _, [{name, _, ctx}, 1]}]} when is_atom(name) and is_atom(ctx) ->
        {specs, unresolved?} = do_resolve_children(list, bindings, depth + 1)
        {Enum.map(specs, fn {spec, cond?} -> {{name, [], [spec]}, cond?} end), unresolved?}

      _ ->
        {[], true}
    end
  end

  # `a ++ b` — concatenation of two resolvable lists.
  defp do_resolve_children({:++, _meta, [left, right]}, bindings, depth) do
    {l, l_un} = do_resolve_children(left, bindings, depth + 1)
    {r, r_un} = do_resolve_children(right, bindings, depth + 1)
    {l ++ r, l_un or r_un}
  end

  # `if cond do a else b end` — union of both branches. A child missing from
  # any branch is conditional.
  defp do_resolve_children({:if, _meta, [_cond, branches]}, bindings, depth)
       when is_list(branches) do
    do_branch_union(
      [Keyword.get(branches, :do), Keyword.get(branches, :else, [])],
      bindings,
      depth
    )
  end

  # `case x do ... end` — union across every clause body.
  defp do_resolve_children({:case, _meta, [_subject, clauses]}, bindings, depth)
       when is_list(clauses) do
    bodies =
      clauses
      |> Keyword.get(:do, [])
      |> Enum.map(fn
        {:->, _, [_pattern, body]} -> body
        _ -> []
      end)

    do_branch_union(bodies, bindings, depth)
  end

  # A variable — follow its single binding.
  defp do_resolve_children({var, _meta, ctx}, bindings, depth)
       when is_atom(var) and is_atom(ctx) do
    case Map.fetch(bindings, var) do
      {:ok, rhs} -> do_resolve_children(rhs, bindings, depth + 1)
      :error -> {[], true}
    end
  end

  # Function calls, Enum.*, comprehensions, config lookups — out of bounds.
  defp do_resolve_children(_other, _bindings, _depth), do: {[], true}

  defp do_branch_union(branch_exprs, bindings, depth) do
    resolved = Enum.map(branch_exprs, &do_resolve_children(&1, bindings, depth + 1))

    if Enum.any?(resolved, fn {_children, unresolved?} -> unresolved? end) do
      {[], true}
    else
      branch_lists = Enum.map(resolved, fn {children, _} -> children end)

      common =
        branch_lists
        |> Enum.map(fn pairs -> pairs |> Enum.map(&elem(&1, 0)) |> MapSet.new() end)
        |> Enum.reduce(&MapSet.intersection/2)

      # Conditionality accumulates outward. A child already flagged conditional
      # by an inner branch (a tier gated on GIULIA_ROLE) stays conditional even
      # when the variable holding it appears in every branch of an outer `if` —
      # dropping the inner flag here would report env-gated children as
      # unconditionally started.
      merged =
        branch_lists
        |> Enum.concat()
        |> Enum.uniq_by(&elem(&1, 0))
        |> Enum.map(fn {spec, inner_conditional?} ->
          {spec, inner_conditional? or not MapSet.member?(common, spec)}
        end)

      {merged, false}
    end
  end

  # ============================================================================
  # Child-spec shapes
  # ============================================================================

  @doc """
  Render one child-spec AST node into a child map, or `nil` when the shape
  carries no statically determinable module.

  Handles the forms in general use: bare module alias, `{module, opts}`,
  a full `%{id:, start:, restart:}` spec map, `Supervisor.child_spec/2`, and
  the Erlang `{id, {m, f, a}, restart, shutdown, type, modules}` tuple.
  """
  @spec child_from_spec(Macro.t(), non_neg_integer(), boolean()) :: child() | nil
  def child_from_spec(spec, order, conditional?)

  # `Supervisor.child_spec(child, overrides)` — unwrap to the inner spec,
  # letting the overrides supply restart/id.
  def child_from_spec(
        {{:., _, [{:__aliases__, _, [:Supervisor]}, :child_spec]}, _meta, [inner, overrides]},
        order,
        conditional?
      ) do
    case child_from_spec(inner, order, conditional?) do
      nil ->
        nil

      child ->
        case keyword_value(overrides, :restart) do
          nil -> child
          restart -> %{child | restart: render_restart(restart)}
        end
    end
  end

  # `%{id: ..., start: {Mod, :start_link, []}, restart: ...}`
  def child_from_spec({:%{}, _meta, pairs}, order, conditional?) when is_list(pairs) do
    # `{Mod, :start_link, []}` is a three-element tuple, which the AST
    # represents as `{:{}, meta, [mod, fun, args]}` — only two-element tuples
    # stay literal.
    module =
      case keyword_value(pairs, :start) do
        {:{}, _meta, [mod_ast, _fun, _args]} -> render_module(mod_ast)
        _ -> pairs |> keyword_value(:id) |> render_module()
      end

    build_child(module, keyword_value(pairs, :restart), order, conditional?)
  end

  # Erlang tuple spec: `{Id, {Mod, Fun, Args}, Restart, Shutdown, Type, Modules}`.
  def child_from_spec(
        {:{}, _meta, [_id, {:{}, _, [mod_ast, _fun, _args]}, restart, _shutdown, _type, _mods]},
        order,
        conditional?
      ) do
    build_child(render_module(mod_ast), restart, order, conditional?)
  end

  # `{Module, opts}` — the most common tuple form.
  def child_from_spec({mod_ast, opts}, order, conditional?) do
    case render_module(mod_ast) do
      nil ->
        nil

      module ->
        name = opts |> keyword_value(:name) |> render_name()
        child = build_child(module, nil, order, conditional?)
        if name, do: %{child | key: name}, else: child
    end
  end

  # Bare module alias.
  def child_from_spec({:__aliases__, _, _} = mod_ast, order, conditional?) do
    build_child(render_module(mod_ast), nil, order, conditional?)
  end

  def child_from_spec(_other, _order, _conditional?), do: nil

  defp build_child(nil, _restart, _order, _conditional?), do: nil

  defp build_child(module, restart, order, conditional?) do
    %{
      key: module,
      module: module,
      restart: render_restart(restart),
      order: order,
      conditional: conditional?
    }
  end

  # ============================================================================
  # Merge
  # ============================================================================

  # Union children per process key across every call site. Ordering follows
  # first appearance; a child absent from any contributing site stays flagged
  # conditional.
  defp merge_by_key(declarations) do
    declarations
    |> Enum.group_by(& &1.key)
    |> Enum.map(fn {key, decls} ->
      children =
        decls
        |> Enum.flat_map(& &1.children)
        |> Enum.uniq_by(& &1.key)
        |> Enum.with_index()
        |> Enum.map(fn {child, idx} -> %{child | order: idx} end)

      %{
        key: key,
        module: Enum.find_value(decls, & &1.module),
        registered_name: Enum.find_value(decls, & &1.registered_name),
        dynamic: Enum.any?(decls, & &1.dynamic),
        strategy: Enum.find_value(decls, & &1.strategy),
        children: children,
        children_unresolved: Enum.any?(decls, & &1.children_unresolved)
      }
    end)
    |> Enum.sort_by(& &1.key)
  end

  # ============================================================================
  # Rendering — AST to stable string keys
  # ============================================================================

  defp keyword_value(list, key) when is_list(list) do
    Enum.find_value(list, fn
      {^key, value} -> value
      _ -> nil
    end)
  end

  defp keyword_value(_other, _key), do: nil

  defp render_module({:__aliases__, _meta, parts}) do
    if Enum.all?(parts, &is_atom/1), do: Enum.join(parts, "."), else: nil
  end

  defp render_module(atom) when is_atom(atom) and not is_nil(atom), do: inspect(atom)
  defp render_module(_other), do: nil

  # Registered names are either module aliases (`name: Giulia.Registry`) or
  # bare atoms (`name: :my_server`). Bare atoms keep their leading colon so a
  # name can never collide with a module key.
  defp render_name(ast), do: render_name(ast, nil)

  # `enclosing` resolves `name: __MODULE__`. Nil when the caller has no module
  # in hand (a child spec's own `name:`), in which case an unresolvable name
  # yields nil and the child falls back to its module — a missing name is
  # recoverable, a wrong one is not.
  defp render_name({:__MODULE__, _meta, ctx}, enclosing) when is_atom(ctx), do: enclosing
  defp render_name({:__aliases__, _, _} = alias_ast, _enclosing), do: render_module(alias_ast)

  # The resolution sentinel must never become a vertex key.
  defp render_name(:unresolved, _enclosing), do: nil

  defp render_name(atom, _enclosing) when is_atom(atom) and not is_nil(atom), do: inspect(atom)
  defp render_name(_other, _enclosing), do: nil

  defp render_atom(atom) when is_atom(atom) and not is_nil(atom), do: Atom.to_string(atom)
  defp render_atom(_other), do: nil

  defp render_restart(r) when r in [:permanent, :transient, :temporary], do: r
  defp render_restart(_other), do: :unknown
end
