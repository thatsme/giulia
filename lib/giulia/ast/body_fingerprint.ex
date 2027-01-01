defmodule Giulia.AST.BodyFingerprint do
  @moduledoc """
  A fingerprint of what each `def` and `defp` of a file does, equal for two
  functions whose code differs only in names and layout.

  The whole function is fingerprinted: all its clauses in order, each with its
  argument patterns, default values, guard and body. Left out are the names of
  variables, the function's own name (a recursive call is "itself"), `def`
  against `defp`, and everything the syntax tree does not hold or keeps as
  metadata: lines, comments, `do:` against `do ... end`, parentheses, the
  separators of numbers, the delimiters of strings and sigils. `x |> f(a)` is
  the call `f(x, a)`.

  Variables are numbered by first appearance, anew in each clause; every `_` is
  a variable of its own. Literals are part of the fingerprint. Module names are
  too, in full, resolved through the aliases in effect.

  What a module gives a meaning of its own (`@timeout`, `__MODULE__`, a call to
  a local or imported function) is compared as written and listed in
  `module_names`, since two functions with one fingerprint may differ there.

  `size` counts variables, literals, module names, calls and operators. Tuples,
  lists, maps, blocks and keywords such as `do` count only by what they hold.

  Functions inside `quote`, with a computed name or without a body have no
  fingerprint, and nor have those of a generated file: one whose opening
  comment says both "generated" and "do not edit".
  """

  alias Giulia.AST.LexicalScope
  alias Giulia.AST.Pipe

  @type t :: %{
          hash: String.t(),
          size: non_neg_integer(),
          end_line: pos_integer(),
          module_names: [String.t()]
        }

  @modules [:defmodule, :defimpl, :defprotocol]
  @own_modules [:__MODULE__, :__DIR__, :__ENV__, :__CALLER__]
  @structure [:__block__, :{}, :%{}, :%, :<<>>, :->, :when]
  @block_keys [:do, :else, :rescue, :catch, :after]
  @kernel_names [Kernel, Kernel.SpecialForms]
                |> Enum.flat_map(&(&1.__info__(:functions) ++ &1.__info__(:macros)))
                |> MapSet.new(&elem(&1, 0))

  @doc """
  `functions`, as extracted from `ast`, each with its fingerprint under
  `:body` where it has one. `source` is the text `ast` was parsed from.
  """
  @spec attach([map()], Macro.t(), String.t()) :: [map()]
  def attach(functions, ast, source) do
    if generated?(source) do
      functions
    else
      bodies = fingerprints(ast)

      Enum.map(functions, fn function ->
        case Map.fetch(bodies, {function.name, function.arity, function.line}) do
          {:ok, body} -> Map.put(function, :body, body)
          :error -> function
        end
      end)
    end
  end

  defp generated?(source) do
    opening =
      source
      |> String.splitter(["\r\n", "\n"])
      |> Stream.map(&String.trim/1)
      |> Enum.take_while(&(&1 == "" or String.starts_with?(&1, "#")))
      |> Enum.join(" ")

    opening =~ ~r/generated/i and opening =~ ~r/do\s+not\s+edit/i
  end

  # Keyed by name, arity and the line of the first clause, as the extracted
  # functions are: the siblings of a multi-type `defimpl` share one body.
  defp fingerprints(ast) do
    ast
    |> clauses(LexicalScope.new(), [])
    |> Enum.reverse()
    |> Enum.group_by(& &1.function)
    |> Enum.filter(fn {_function, clauses} -> Enum.any?(clauses, &(&1.body != [])) end)
    |> Map.new(fn {{_module, name, arity}, [first | _] = clauses} ->
      {{name, arity, first.line}, fingerprint(clauses, name, arity)}
    end)
  end

  defp fingerprint(clauses, name, arity) do
    own = {name, min_arity(clauses, arity)..arity}

    {forms, {size, names}} =
      clauses
      |> Enum.reject(&(&1.body == [] and defaults(&1.args) == 0))
      |> Enum.map_reduce({0, MapSet.new()}, fn clause, {size, names} ->
        state = %{vars: %{}, next: 0, size: size, names: names}
        context = %{scope: clause.scope, own: own}
        {form, state} = form([clause.args, clause.guard, clause.body], state, context)
        {form, {state.size, state.names}}
      end)

    %{
      hash: hash(forms),
      size: size,
      end_line: List.last(clauses).end_line,
      module_names: Enum.sort(names)
    }
  end

  defp hash(forms) do
    :sha256
    |> :crypto.hash(:erlang.term_to_binary(forms, [:deterministic]))
    |> Base.encode16(case: :lower)
  end

  defp min_arity(clauses, arity),
    do: arity - (clauses |> Enum.map(&defaults(&1.args)) |> Enum.max())

  defp defaults(args), do: Enum.count(args, &match?({:\\, _, _}, &1))

  # ============================================================================
  # Clauses, with the aliases in effect where they stand
  # ============================================================================

  defp clauses({:__block__, _, nodes}, scope, acc) when is_list(nodes) do
    {_scope, acc} =
      Enum.reduce(nodes, {scope, acc}, fn node, {scope, acc} ->
        if LexicalScope.directive?(node) do
          {LexicalScope.apply_directive(node, scope), acc}
        else
          {LexicalScope.alias_nested_module(node, scope), clauses(node, scope, acc)}
        end
      end)

    acc
  end

  defp clauses({:quote, _, _}, _scope, acc), do: acc

  defp clauses({definer, meta, [name | rest]}, scope, acc) when definer in @modules do
    # The position tells apart modules whose names are equal or not literal.
    scope = %{scope | module: module_name(definer, name, scope) || "#{inspect(meta[:line])}"}
    clauses(rest, scope, acc)
  end

  defp clauses({definer, meta, [head | body]} = node, scope, acc) when definer in [:def, :defp] do
    {head, guard} =
      case head do
        {:when, _, [head, guard]} -> {head, guard}
        head -> {head, []}
      end

    case head do
      {name, _, args} when is_atom(name) and name != :unquote ->
        args = if is_list(args), do: args, else: []

        clause = %{
          function: {scope.module, name, length(args)},
          line: Keyword.get(meta, :line, 0),
          end_line: Sourceror.get_end_line(node, Keyword.get(meta, :line, 1)),
          args: args,
          guard: guard,
          body: body,
          scope: LexicalScope.with_body_directives(scope, body)
        }

        [clause | acc]

      _ ->
        acc
    end
  end

  defp clauses({_, _, args}, scope, acc) when is_list(args), do: clauses(args, scope, acc)
  defp clauses({_key, value}, scope, acc), do: clauses(value, scope, acc)

  defp clauses(nodes, scope, acc) when is_list(nodes),
    do: Enum.reduce(nodes, acc, &clauses(&1, scope, &2))

  defp clauses(_, _scope, acc), do: acc

  defp module_name(:defmodule, {:__aliases__, _, _} = name, %{module: nil}),
    do: written_name(name)

  defp module_name(:defmodule, {:__aliases__, _, _} = name, %{module: outer}),
    do: if(written = written_name(name), do: "#{outer}.#{written}")

  defp module_name(_definer, _name, _scope), do: nil

  defp written_name({:__aliases__, _, parts}),
    do: if(Enum.all?(parts, &is_atom/1), do: Enum.map_join(parts, ".", &Atom.to_string/1))

  # ============================================================================
  # Normal form
  # ============================================================================

  # Sourceror wraps literals, lists and pairs in a block of one.
  defp form({:__block__, meta, [value]}, state, context) do
    if is_list(value) and meta[:delimiter] != nil,
      do: literal(value, state),
      else: form(value, state, context)
  end

  defp form({:@, _, [{name, _, context}]}, state, _context)
       when is_atom(name) and is_atom(context),
       do: {{:attribute, name}, state |> count() |> module_name_used("@#{name}")}

  defp form({:__aliases__, _, _} = node, state, context), do: module(node, state, context)

  defp form({:|>, _, [left, right]}, state, context) do
    case Pipe.piped_call(right) do
      {target, meta, [:__piped__ | args]} -> form({target, meta, [left | args]}, state, context)
      _ -> parts(:|>, [left, right], count(state), context)
    end
  end

  # A capture `&name/2` of a local function holds the name as a variable.
  defp form({:&, _, [{:/, _, [{name, _, args}, arity]}]}, state, context)
       when is_atom(name) and is_atom(args) do
    arity = literal_value(arity)

    if own?(name, arity, context),
      do: {{:capture, :itself, arity}, count(state)},
      else: {{:capture, name, arity}, state |> count() |> local_call(name, arity)}
  end

  # String interpolation: `Kernel.to_string(x)::binary` inside `<<>>`.
  defp form(
         {:"::", _, [{{:., _, [Kernel, :to_string]}, _, [value]}, {:binary, _, args}]},
         state,
         context
       )
       when is_atom(args) do
    {value, state} = form(value, state, context)
    {{:interpolation, value}, state}
  end

  defp form({:"::", _, [value, type]}, state, context) do
    {value, state} = form(value, count(state), context)
    {type, state} = segment_type(type, state, context)
    {{:"::", value, type}, state}
  end

  defp form({{:., _, [target, name]}, _, args}, state, context)
       when is_atom(name) and is_list(args) do
    {target, state} = form(target, count(state), context)
    {args, state} = form(args, state, context)
    {{:remote, target, name, args}, state}
  end

  defp form({{:., _, target}, _, args}, state, context) when is_list(args),
    do: parts(:apply, [target, args], count(state), context)

  defp form({name, _, args}, state, _context) when is_atom(name) and is_atom(args),
    do: variable(name, state)

  defp form({name, _, args}, state, context) when name in @structure,
    do: parts(name, args, state, context)

  defp form({name, _, args}, state, context) when is_atom(name) and is_list(args) do
    arity = length(args)

    cond do
      sigil?(name) -> sigil(name, args, state, context)
      own?(name, arity, context) -> parts(:itself, args, count(state), context)
      true -> parts(name, args, state |> count() |> local_call(name, arity), context)
    end
  end

  defp form({target, _, args}, state, context) when is_list(args),
    do: parts(:apply, [target, args], count(state), context)

  defp form({{:__block__, _, [key]}, value}, state, context) when key in @block_keys do
    {value, state} = form(value, state, context)
    {{:section, key, value}, state}
  end

  defp form({left, right}, state, context) do
    {left, state} = form(left, state, context)
    {right, state} = form(right, state, context)
    {{:pair, left, right}, state}
  end

  defp form(nodes, state, context) when is_list(nodes),
    do: Enum.map_reduce(nodes, state, &form(&1, &2, context))

  defp form(value, state, _context), do: literal(value, state)

  defp parts(tag, nodes, state, context) do
    {nodes, state} = form(nodes, state, context)
    {{:call, tag, nodes}, state}
  end

  defp literal(value, state), do: {{:literal, value}, count(state)}

  defp literal_value({:__block__, _, [value]}), do: value
  defp literal_value(value), do: value

  defp module({:__aliases__, _, [first | rest] = parts} = node, state, context) do
    case written_name(node) do
      nil ->
        {first, state} = form(first, state, context)
        {{:module, first, Enum.filter(rest, &is_atom/1), length(parts)}, state}

      name ->
        {{:module, LexicalScope.expand(name, context.scope)}, count(state)}
    end
  end

  defp variable(name, state) when name in @own_modules,
    do: {{:special, name}, state |> count() |> module_name_used(Atom.to_string(name))}

  defp variable(:__STACKTRACE__, state), do: {{:special, :__STACKTRACE__}, count(state)}

  defp variable(name, %{vars: vars} = state) when name != :_ and is_map_key(vars, name),
    do: {{:variable, vars[name]}, count(state)}

  defp variable(name, %{next: next} = state) do
    vars = if name == :_, do: state.vars, else: Map.put(state.vars, name, next)
    {{:variable, next}, count(%{state | vars: vars, next: next + 1})}
  end

  # Right of `::` a bare name is a type, not a variable: `<<n::binary>>`.
  defp segment_type({operator, _, [left, right]}, state, context) when operator in [:-, :*] do
    {left, state} = segment_type(left, state, context)
    {right, state} = segment_type(right, state, context)
    {{operator, left, right}, state}
  end

  defp segment_type({name, _, args}, state, _context) when is_atom(name) and is_atom(args),
    do: {{:type, name}, state}

  defp segment_type({name, _, args}, state, context) when is_atom(name) and is_list(args) do
    {args, state} = form(args, state, context)
    {{:type, name, args}, state}
  end

  defp segment_type(node, state, context), do: form(node, state, context)

  defp sigil?(name), do: name |> Atom.to_string() |> String.starts_with?("sigil_")

  defp sigil(name, [text, modifiers], state, context) do
    {text, state} = form(text, local_call(state, name, 2), context)
    {{:sigil, name, text, modifiers}, state}
  end

  defp sigil(name, args, state, context),
    do: parts(name, args, state |> count() |> local_call(name, length(args)), context)

  defp own?(name, arity, %{own: {own_name, arities}}), do: name == own_name and arity in arities

  defp local_call(state, name, arity) do
    if MapSet.member?(@kernel_names, name) or
         (is_integer(arity) and Macro.operator?(name, arity)),
       do: state,
       else: module_name_used(state, "#{name}/#{arity}")
  end

  defp module_name_used(state, name), do: %{state | names: MapSet.put(state.names, name)}
  defp count(state), do: %{state | size: state.size + 1}
end
