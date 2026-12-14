defmodule Giulia.Knowledge.UndefinedCalls.Walker do
  @moduledoc """
  Collects every call site of a parsed file together with the lexical
  scope it appears in, for undefined-call checking from source.

  The whole module body is walked, not only function bodies, so calls in
  module-level macro blocks (`test`, `describe`, `setup`, schema DSLs) are
  collected too. What is and is not a call follows the compiler:

    * a piped call `x |> f(y)` has arity 2; `&f/2` and `&Mod.f/2` are calls;
    * `{name, meta, nil}` is a variable, not a call;
    * nothing inside `quote` is a call of the enclosing module, except the
      expressions under `unquote`/`unquote_splicing`;
    * function heads contribute only default values and guards;
    * typespec attributes (`@spec`, `@type`, `@callback`, ...) and bitstring
      segment types (`<<x::size(8)>>`) are not calls;
    * special forms and syntax nodes (`->`, `when`, `|`, `<-`, `\\\\`) are
      not recorded.

  Each call carries an `id` and the `id` of its `parent`: the nearest
  recorded call in whose arguments it appears (`nil` at the top level), so
  the chain of calls enclosing a call is known.

  Scope is threaded through sibling statements the way the compiler does
  it (see `Giulia.AST.LexicalScope`); a nested `defmodule` inherits the
  directives declared before it and is aliased in the enclosing scope.

  Alongside the calls the walk records per-module facts that define
  functions the definition index does not list: `use`, `@before_compile`,
  `defstruct`/`defexception`, `defprotocol`, `defimpl` and `@callback`;
  and what each project module injects when used: the contributions
  (`Giulia.Knowledge.UndefinedCalls.Using`) of the `quote` bodies of its
  `defmacro __using__` and `defmacro __before_compile__`, and of the
  `using` blocks of an `ExUnit.CaseTemplate`.
  """

  alias Giulia.AST.Extraction
  alias Giulia.AST.LexicalScope
  alias Giulia.Knowledge.UndefinedCalls.Using

  @def_types [:def, :defp, :defmacro, :defmacrop, :defguard, :defguardp, :defdelegate]
  @module_kinds [:defmodule, :defprotocol, :defimpl]
  @typespec_attrs [:spec, :type, :typep, :opaque, :callback, :macrocallback]
  @syntax [:->, :when, :|, :<-, :\\, :"::"]
  @directives [:alias, :import, :use, :require]
  @special_forms Kernel.SpecialForms.__info__(:macros) |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

  @type call :: %{
          id: non_neg_integer(),
          parent: non_neg_integer() | nil,
          module: String.t() | nil,
          kind: :local | :remote,
          target: String.t() | nil,
          name: atom(),
          arity: non_neg_integer(),
          line: non_neg_integer(),
          scope: non_neg_integer()
        }

  @type module_facts :: %{
          kinds: [atom()],
          uses: [String.t()],
          before_compile: [String.t()],
          struct: boolean(),
          callbacks: boolean(),
          using: [Using.contribution()],
          using_quoteless: boolean(),
          before_compile_defs: [Using.contribution()],
          template_using: [Using.contribution()]
        }

  @type result :: %{
          calls: [call()],
          scopes: %{
            non_neg_integer() => %{imports: [LexicalScope.import_spec()], uses: [String.t()]}
          },
          modules: %{String.t() => module_facts()},
          use_opts: %{String.t() => String.t() | nil}
        }

  @doc """
  Walk a Sourceror AST. Each call carries the id of its scope in
  `scopes` (imports and `use` in effect at the call), so files with many
  calls share one copy of each distinct scope.
  """
  @spec walk(Macro.t()) :: result()
  def walk(ast) do
    initial = %{calls: [], scopes: %{}, modules: %{}, use_opts: %{}, next_id: 0, enclosing: []}
    {_scope, st} = walk_seq([ast], LexicalScope.new(), :module, initial)

    %{
      calls: Enum.reverse(st.calls),
      scopes: Map.new(st.scopes, fn {scope, id} -> {id, scope} end),
      modules: st.modules,
      use_opts: st.use_opts
    }
  end

  # Statements of one block, in order: directives extend the scope for the
  # statements after them.
  defp walk_seq(stmts, scope, ctx, st) do
    Enum.reduce(stmts, {scope, st}, fn stmt, {sc, acc} ->
      cond do
        LexicalScope.directive?(stmt) ->
          next = LexicalScope.apply_directive(stmt, sc)
          acc = acc |> note_uses(sc, next, ctx) |> note_use_opts(stmt, sc, next)
          {next, acc}

        true ->
          acc = walk(stmt, sc, ctx, acc)
          {nested_module_alias(stmt, sc), acc}
      end
    end)
  end

  defp walk({:quote, _, args}, scope, ctx, st), do: walk_unquotes(args, scope, ctx, st)

  defp walk({:__block__, _, stmts}, scope, ctx, st) when is_list(stmts) do
    {_scope, st} = walk_seq(stmts, scope, ctx, st)
    st
  end

  defp walk({kind, _, _} = node, scope, _ctx, st) when kind in @module_kinds do
    case Extraction.module_frame(node, scope.module) do
      {:ok, name, body} ->
        st = update_module(st, name, &%{&1 | kinds: Enum.uniq([kind | &1.kinds])})
        walk(body, %{scope | module: name}, :module, st)

      :skip ->
        st
    end
  end

  defp walk({def_type, _, [head | rest]}, scope, ctx, st) when def_type in @def_types do
    st = note_injecting_macro(def_type, head, rest, scope, ctx, st)
    st = walk_head(head, scope, st)
    walk(rest, scope, :fn, st)
  end

  # `using do ... end` in an ExUnit.CaseTemplate.
  defp walk({:using, _, args} = node, scope, :module, st) when is_list(args) do
    st =
      if "ExUnit.CaseTemplate" in scope.uses do
        contributions = quote_contributions(args, scope)

        update_module(st, scope.module, fn facts ->
          %{facts | template_using: facts.template_using ++ contributions}
        end)
      else
        st
      end

    walk_local_call(node, 0, scope, :module, st)
  end

  defp walk({:@, _, [{attr, _, args}]}, scope, ctx, st) when is_atom(attr) do
    cond do
      attr in [:callback, :macrocallback] and ctx == :module ->
        update_module(st, scope.module, &%{&1 | callbacks: true})

      attr in @typespec_attrs ->
        st

      attr == :before_compile and ctx == :module and is_list(args) ->
        subjects = Enum.map(args, &module_subject(&1, scope))
        update_module(st, scope.module, &%{&1 | before_compile: &1.before_compile ++ subjects})

      is_list(args) ->
        walk(args, scope, ctx, st)

      true ->
        st
    end
  end

  # A directive that is a whole block on its own (`do: use GenServer`):
  # its scope ends with the block, but a module-level `use` still counts.
  defp walk({directive, _, args} = node, scope, ctx, st)
       when directive in @directives and is_list(args) do
    {_scope, st} = walk_seq([node], scope, ctx, st)
    st
  end

  defp walk({struct_kind, _, args} = node, scope, ctx, st)
       when struct_kind in [:defstruct, :defexception] and is_list(args) do
    st = if ctx == :module, do: update_module(st, scope.module, &%{&1 | struct: true}), else: st
    walk_local_call(node, 0, scope, ctx, st)
  end

  defp walk({:|>, _, [lhs, rhs]}, scope, ctx, st) do
    st = walk(lhs, scope, ctx, st)
    walk_call(rhs, 1, scope, ctx, st)
  end

  defp walk({:&, _, [{:/, _, [ref, arity_ast]}]} = node, scope, ctx, st) do
    case {ref, unwrap(arity_ast)} do
      {{name, meta, context}, arity}
      when is_atom(name) and is_atom(context) and is_integer(arity) ->
        record(st, :local, nil, name, arity, meta, scope)

      {{{:., _, [mod_ast, fname]}, meta, []}, arity} when is_atom(fname) and is_integer(arity) ->
        case remote_module(mod_ast, scope) do
          {:ok, mod} -> record(st, :remote, mod, fname, arity, meta, scope)
          :skip -> walk_children(node, scope, ctx, st)
        end

      _ ->
        walk_children(node, scope, ctx, st)
    end
  end

  defp walk({:<<>>, _, segments}, scope, ctx, st) when is_list(segments),
    do: Enum.reduce(segments, st, &walk_segment(&1, scope, ctx, &2))

  defp walk({{:., _, [_mod_ast, fname]}, _meta, args} = node, scope, ctx, st)
       when is_atom(fname) and is_list(args),
       do: walk_call(node, 0, scope, ctx, st)

  defp walk({name, _meta, args} = node, scope, ctx, st) when is_atom(name) and is_list(args),
    do: walk_local_call(node, 0, scope, ctx, st)

  defp walk({head, _meta, args}, scope, ctx, st) when is_list(args) do
    st = walk(head, scope, ctx, st)
    walk(args, scope, ctx, st)
  end

  defp walk({left, right}, scope, ctx, st),
    do: walk(right, scope, ctx, walk(left, scope, ctx, st))

  defp walk(list, scope, ctx, st) when is_list(list),
    do: Enum.reduce(list, st, &walk(&1, scope, ctx, &2))

  defp walk(_literal_or_variable, _scope, _ctx, st), do: st

  # A bitstring segment: the type after `::` (`binary-size(n)`) is not a
  # call. A comprehension generator `<<x::binary-size(n) <- data>>` wraps
  # the segment in `<-`.
  defp walk_segment({:"::", _, [value, _type]}, scope, ctx, st), do: walk(value, scope, ctx, st)

  defp walk_segment({:<-, _, [segment, source]}, scope, ctx, st),
    do: walk(source, scope, ctx, walk_segment(segment, scope, ctx, st))

  defp walk_segment(segment, scope, ctx, st), do: walk(segment, scope, ctx, st)

  # A call whose arity is `extra` more than its argument list (the
  # right-hand side of a pipe). Anything that is not a call is walked as is.
  defp walk_call({{:., _, [mod_ast, fname]}, meta, args}, extra, scope, ctx, st)
       when is_atom(fname) and is_list(args) do
    case remote_module(mod_ast, scope) do
      {:ok, mod} ->
        st
        |> record(:remote, mod, fname, length(args) + extra, meta, scope)
        |> within_last_call(&walk(args, scope, ctx, &1))

      :skip ->
        walk(args, scope, ctx, walk(mod_ast, scope, ctx, st))
    end
  end

  defp walk_call({name, _meta, args} = node, extra, scope, ctx, st)
       when is_atom(name) and is_list(args) and name not in @directives,
       do: walk_local_call(node, extra, scope, ctx, st)

  defp walk_call(node, _extra, scope, ctx, st), do: walk(node, scope, ctx, st)

  defp walk_local_call({name, meta, args}, extra, scope, ctx, st) do
    if name in @special_forms or name in @syntax do
      walk(args, scope, ctx, st)
    else
      st
      |> record(:local, nil, name, length(args) + extra, meta, scope)
      |> within_last_call(&walk(args, scope, ctx, &1))
    end
  end

  # Walk the arguments of the call just recorded with it as their parent.
  defp within_last_call(%{next_id: next, enclosing: enclosing} = st, walk_args) do
    st = walk_args.(%{st | enclosing: [next - 1 | enclosing]})
    %{st | enclosing: enclosing}
  end

  defp walk_children({_head, _meta, args}, scope, ctx, st), do: walk(args, scope, ctx, st)

  # Function heads: only default values and guards are evaluated.
  defp walk_head({:when, _, [call | guards]}, scope, st) do
    st = walk(guards, scope, :fn, st)
    walk_head(call, scope, st)
  end

  defp walk_head({_name, _, args}, scope, st) when is_list(args) do
    Enum.reduce(args, st, fn
      {:\\, _, [_pattern, default]}, acc -> walk(default, scope, :fn, acc)
      _pattern, acc -> acc
    end)
  end

  defp walk_head(_head, _scope, st), do: st

  defp walk_unquotes(args, scope, ctx, st) do
    {_args, st} =
      Macro.prewalk(args, st, fn
        {unquote_kind, _, [expr]}, acc when unquote_kind in [:unquote, :unquote_splicing] ->
          {:unquoted, walk(expr, scope, ctx, acc)}

        node, acc ->
          {node, acc}
      end)

    st
  end

  defp remote_module({:__aliases__, _, parts}, scope) when is_list(parts) do
    if Enum.all?(parts, &(is_atom(&1) or match?({:__MODULE__, _, _}, &1))) do
      name =
        parts
        |> Enum.map(fn
          {:__MODULE__, _, _} -> "__MODULE__"
          part -> Atom.to_string(part)
        end)
        |> Enum.join(".")

      {:ok, LexicalScope.expand(name, scope)}
    else
      :skip
    end
  end

  defp remote_module({:__MODULE__, _, _}, %{module: module}) when is_binary(module),
    do: {:ok, module}

  defp remote_module({:__block__, _, [atom]}, scope) when is_atom(atom),
    do: remote_module(atom, scope)

  defp remote_module(atom, _scope)
       when is_atom(atom) and not is_nil(atom) and not is_boolean(atom),
       do: {:ok, String.replace_prefix(Atom.to_string(atom), "Elixir.", "")}

  defp remote_module(_mod_ast, _scope), do: :skip

  defp module_subject(ast, scope) do
    case remote_module(ast, scope) do
      {:ok, name} -> name
      :skip -> "unresolved"
    end
  end

  defp record(st, kind, target, name, arity, meta, scope) do
    key = %{imports: scope.imports, uses: scope.uses}

    {id, scopes} =
      case Map.fetch(st.scopes, key) do
        {:ok, id} -> {id, st.scopes}
        :error -> {map_size(st.scopes), Map.put(st.scopes, key, map_size(st.scopes))}
      end

    call = %{
      id: st.next_id,
      parent: List.first(st.enclosing),
      module: scope.module,
      kind: kind,
      target: target,
      name: name,
      arity: arity,
      line: Keyword.get(meta, :line, 0),
      scope: id
    }

    %{st | calls: [call | st.calls], scopes: scopes, next_id: st.next_id + 1}
  end

  defp note_injecting_macro(:defmacro, head, rest, scope, :module, st) do
    case macro_name(head) do
      :__using__ ->
        contributions = quote_contributions(rest, scope)

        update_module(st, scope.module, fn facts ->
          %{
            facts
            | using: facts.using ++ contributions,
              using_quoteless: facts.using_quoteless or contributions == []
          }
        end)

      :__before_compile__ ->
        contributions = quote_contributions(rest, scope)

        update_module(st, scope.module, fn facts ->
          %{facts | before_compile_defs: facts.before_compile_defs ++ contributions}
        end)

      _ ->
        st
    end
  end

  defp note_injecting_macro(_def_type, _head, _rest, _scope, _ctx, st), do: st

  defp macro_name({:when, _, [call | _]}), do: macro_name(call)
  defp macro_name({name, _, _}) when is_atom(name), do: name
  defp macro_name(_), do: nil

  # Contributions of every `quote` body under `ast` (not nested quotes).
  defp quote_contributions(ast, scope) do
    {_ast, bodies} =
      Macro.prewalk(ast, [], fn
        {:quote, _, args}, acc when is_list(args) -> {:quoted, [quote_body(args) | acc]}
        node, acc -> {node, acc}
      end)

    bodies
    |> Enum.reverse()
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&Using.from_quote(&1, scope, scope.module))
  end

  defp quote_body(args) do
    case List.last(args) do
      kw when is_list(kw) ->
        Enum.find_value(kw, fn
          {key, body} -> if unwrap(key) == :do, do: body
          _ -> nil
        end)

      _ ->
        nil
    end
  end

  # The option expression of each `use`, by used module (first seen).
  defp note_use_opts(st, {:use, _, _} = stmt, before, after_directive) do
    case {after_directive.uses -- before.uses, Extraction.directive_info(stmt)} do
      {[module], {:ok, info}} ->
        %{st | use_opts: Map.put_new(st.use_opts, module, Map.get(info, :opts))}

      _ ->
        st
    end
  end

  defp note_use_opts(st, _stmt, _before, _after), do: st

  # `use` at module level also defines functions in that module.
  defp note_uses(st, before, after_directive, :module) when is_binary(before.module) do
    case after_directive.uses -- before.uses do
      [] -> st
      added -> update_module(st, before.module, &%{&1 | uses: &1.uses ++ added})
    end
  end

  defp note_uses(st, _before, _after, _ctx), do: st

  # `defmodule Inner` nested in `Outer` makes `Inner` an alias of
  # `Outer.Inner` in the enclosing scope (first segment for dotted names).
  defp nested_module_alias({:defmodule, _, [{:__aliases__, _, [first | _]} | _]}, scope)
       when is_atom(first) and is_binary(scope.module) do
    short = Atom.to_string(first)
    put_in(scope, [:aliases, short], "#{scope.module}.#{short}")
  end

  defp nested_module_alias(_stmt, scope), do: scope

  defp update_module(st, nil, _fun), do: st

  defp update_module(st, name, fun) do
    facts =
      Map.get(st.modules, name, %{
        kinds: [],
        uses: [],
        before_compile: [],
        struct: false,
        callbacks: false,
        using: [],
        using_quoteless: false,
        before_compile_defs: [],
        template_using: []
      })

    %{st | modules: Map.put(st.modules, name, fun.(facts))}
  end

  defp unwrap({:__block__, _, [value]}), do: value
  defp unwrap(value), do: value
end
