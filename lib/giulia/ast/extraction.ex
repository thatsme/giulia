defmodule Giulia.AST.Extraction do
  @moduledoc """
  AST metadata extraction — modules, functions, imports, types, specs,
  callbacks, structs, and docs.

  All functions take a parsed AST (Macro.t()) and return lists of
  structured metadata maps. Uses Macro.prewalk for traversal.
  """

  alias Giulia.AST.Complexity

  # ============================================================================
  # Module Extraction
  # ============================================================================

  @doc """
  Extract module definitions from AST.

  Walks the AST with `Macro.traverse/4` so that nested modules are
  qualified by their enclosing namespace (`defmodule Outer do
  defmodule Inner do ... end end` emits both `Outer` and
  `Outer.Inner` as distinct entries).

  Recognizes three module-producing constructs:
    * `defmodule Name`
    * `defprotocol Name` — compiles to a module
    * `defimpl Proto, for: Type` — compiles to `Proto.Type` (optionally
      prefixed by the enclosing namespace)
  """
  @spec extract_modules(Macro.t()) :: [Giulia.AST.Processor.module_info()]
  def extract_modules(ast) do
    require Logger

    try do
      {_ast, {modules, _stack}} =
        Macro.traverse(
          ast,
          {[], []},
          &module_traverse_pre/2,
          &module_traverse_post/2
        )

      Enum.reverse(modules)
    rescue
      e ->
        Logger.error("extract_modules rescue: #{Exception.message(e)}")
        []
    catch
      kind, reason ->
        Logger.error("extract_modules catch: #{kind} - #{inspect(reason)}")
        []
    end
  end

  defp module_traverse_pre(node, {mods, stack}) do
    case safe_module_node_info(node) do
      {:ok, local_name, line, body, impl_for} ->
        full_name = qualify(stack, local_name)
        moduledoc = extract_moduledoc_from_body(body)

        # `impl_for` is the protocol name declared by `defimpl Proto, for: T`;
        # nil for plain `defmodule` / `defprotocol`. Carried through so the
        # Builder can synthesize protocol-dispatch edges without having to
        # reverse-engineer the signal from module name patterns.
        mod_info = %{
          name: full_name,
          line: line,
          moduledoc: moduledoc,
          impl_for: impl_for
        }

        {node, {[mod_info | mods], [full_name | stack]}}

      {:ok_multi, local_names, line, body, impl_for} ->
        # Multi-type defimpl: emit N module entries (Elixir compiles
        # `defimpl X, for: [T1, T2, T3]` to three modules `X.T1`, `X.T2`,
        # `X.T3`). Push only the first onto the stack — functions inside
        # are attributed to it. Phase 2 work (out of scope here) would
        # duplicate the function set across siblings; for dead_code the
        # Pass 7 protocol-dispatch edge from the protocol to the first
        # sibling's functions is sufficient exemption.
        moduledoc = extract_moduledoc_from_body(body)

        new_mods =
          Enum.map(local_names, fn local_name ->
            %{
              name: qualify(stack, local_name),
              line: line,
              moduledoc: moduledoc,
              impl_for: impl_for
            }
          end)

        first_full_name = qualify(stack, List.first(local_names))
        {node, {Enum.reverse(new_mods) ++ mods, [first_full_name | stack]}}

      :skip ->
        {node, {mods, stack}}
    end
  end

  defp module_traverse_post(node, {mods, stack}) do
    case safe_module_node_info(node) do
      {:ok, _, _, _, _} ->
        # Pop the module we pushed in pre
        case stack do
          [_top | rest] -> {node, {mods, rest}}
          [] -> {node, {mods, []}}
        end

      {:ok_multi, _, _, _, _} ->
        # Pre pushed only the first sibling; pop one.
        case stack do
          [_top | rest] -> {node, {mods, rest}}
          [] -> {node, {mods, []}}
        end

      :skip ->
        {node, {mods, stack}}
    end
  end

  @doc """
  For a module-producing node (`defmodule`, `defprotocol`, `defimpl`),
  its full name as `extract_modules/1` and `extract_definitions/1` name it,
  given the enclosing module (`nil` at top level), and the node's
  remaining arguments (the `do` block). A multi-type `defimpl` yields its
  first module, the one its functions are attributed to.
  """
  @spec module_frame(Macro.t(), String.t() | nil) :: {:ok, String.t(), Macro.t()} | :skip
  def module_frame(node, enclosing) do
    stack = if enclosing, do: [enclosing], else: []

    case safe_module_node_info(node) do
      {:ok, local_name, _line, body, _impl_for} -> {:ok, qualify(stack, local_name), body}
      {:ok_multi, [first | _], _line, body, _impl_for} -> {:ok, qualify(stack, first), body}
      :skip -> :skip
    end
  end

  # An atom-named module (`defmodule :foo`) is never nested under the
  # enclosing module: the atom is the module's full name.
  defp qualify(_stack, {:absolute, name}), do: name
  defp qualify([], local_name), do: local_name
  defp qualify([top | _rest], local_name), do: "#{top}.#{local_name}"

  # `:"Elixir.Foo.Bar"` names the Elixir module `Foo.Bar`; any other atom
  # (`:foo_bar`) is an Erlang-style module name.
  defp atom_module_name(atom) do
    {:absolute, String.replace_prefix(Atom.to_string(atom), "Elixir.", "")}
  end

  # Safe wrapper that never crashes. Returns
  # `{:ok, local_name, line, body, impl_for}` for module-producing
  # nodes, `:skip` otherwise. `local_name` is the module's name as
  # declared at this level (the enclosing stack prefixes it for nested
  # cases). `impl_for` is the protocol module name for `defimpl` nodes,
  # `nil` for plain `defmodule` / `defprotocol`.
  defp safe_module_node_info(node) do
    try do
      module_node_info(node)
    rescue
      _ -> :skip
    catch
      _, _ -> :skip
    end
  end

  # defmodule Name.Parts do ... end
  defp module_node_info({:defmodule, meta, [{:__aliases__, _, parts} | rest]})
       when is_list(parts) do
    name = parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")
    {:ok, name, Keyword.get(meta, :line, 0), rest, nil}
  end

  # defmodule :atom_name do ... end. Sourceror wraps the atom literal as
  # `{:__block__, _, [atom]}`; the bare-atom form comes from `Code` ASTs.
  defp module_node_info({:defmodule, meta, [{:__block__, _, [module_atom]} | rest]})
       when is_atom(module_atom) do
    {:ok, atom_module_name(module_atom), Keyword.get(meta, :line, 0), rest, nil}
  end

  defp module_node_info({:defmodule, meta, [module_atom | rest]}) when is_atom(module_atom) do
    {:ok, atom_module_name(module_atom), Keyword.get(meta, :line, 0), rest, nil}
  end

  # defprotocol Name do ... end — same shape as defmodule for naming.
  defp module_node_info({:defprotocol, meta, [{:__aliases__, _, parts} | rest]})
       when is_list(parts) do
    name = parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")
    {:ok, name, Keyword.get(meta, :line, 0), rest, nil}
  end

  # defimpl Proto, for: Type do ... end
  # Name is constructed as "Proto.Type". `impl_for` is the protocol
  # module so the Builder can synthesize dispatch edges. Handle both
  # plain-kw ([for: Type]) and Sourceror's __block__-wrapped form.
  # Multi-type form `for: [T1, T2, T3]` returns `{:ok_multi, names, ...}`
  # — Elixir compiles it to N independent impl modules.
  defp module_node_info(
         {:defimpl, meta, [{:__aliases__, _, proto_parts}, [{for_key, type_ast}] | rest]}
       )
       when is_list(proto_parts) do
    proto_name = proto_parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")

    if for_key_is_for?(for_key) do
      case type_ast_to_string(type_ast) do
        {:ok, type_name} ->
          {:ok, "#{proto_name}.#{type_name}", Keyword.get(meta, :line, 0), rest, proto_name}

        {:ok_multi, type_names} ->
          full_names = Enum.map(type_names, fn t -> "#{proto_name}.#{t}" end)
          {:ok_multi, full_names, Keyword.get(meta, :line, 0), rest, proto_name}

        :skip ->
          :skip
      end
    else
      :skip
    end
  end

  defp module_node_info({:defmodule, _meta, _args}), do: :skip
  defp module_node_info(_), do: :skip

  defp for_key_is_for?(:for), do: true
  defp for_key_is_for?({:__block__, _, [:for]}), do: true
  defp for_key_is_for?(_), do: false

  defp type_ast_to_string({:__aliases__, _, parts}) when is_list(parts) do
    {:ok, parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")}
  end

  defp type_ast_to_string({:__block__, _, [{:__aliases__, _, parts}]}) when is_list(parts) do
    {:ok, parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")}
  end

  defp type_ast_to_string(atom) when is_atom(atom), do: {:ok, Atom.to_string(atom)}
  defp type_ast_to_string({:__block__, _, [atom]}) when is_atom(atom), do: {:ok, Atom.to_string(atom)}

  # Multi-type defimpl: `for: [T1, T2, T3]`. Resolve each element via the
  # single-type clauses; if any element fails, skip the whole defimpl
  # (conservative — partial recognition would create misleading half-graphs).
  defp type_ast_to_string(list) when is_list(list) and list != [], do: type_ast_list(list)
  defp type_ast_to_string({:__block__, _, [list]}) when is_list(list) and list != [],
    do: type_ast_list(list)

  defp type_ast_to_string(_), do: :skip

  defp type_ast_list(list) do
    results = Enum.map(list, &type_ast_to_string/1)

    if Enum.all?(results, &match?({:ok, _}, &1)) do
      {:ok_multi, Enum.map(results, fn {:ok, n} -> n end)}
    else
      :skip
    end
  end

  # Extract @moduledoc from module body
  # Handle standard Code.string_to_quoted format
  defp extract_moduledoc_from_body([[do: body]]) do
    extract_moduledoc_from_ast(body)
  end

  defp extract_moduledoc_from_body([_, [do: body]]) do
    extract_moduledoc_from_ast(body)
  end

  # Handle Sourceror format: [[{key_block, body_block}]]
  defp extract_moduledoc_from_body([[{_key_ast, body_ast}]]) do
    extract_moduledoc_from_ast(body_ast)
  end

  defp extract_moduledoc_from_body(_), do: nil

  defp extract_moduledoc_from_ast({:__block__, _, statements}) when is_list(statements) do
    # Can't use Enum.find_value here because false is falsy and would be skipped.
    # Use Enum.reduce_while with {:found, value} tuples instead.
    result =
      Enum.reduce_while(statements, nil, fn stmt, _acc ->
        case stmt do
          {:@, _, [{:moduledoc, _, [doc]}]} when is_binary(doc) -> {:halt, {:found, doc}}
          {:@, _, [{:moduledoc, _, [{:__block__, _, [doc]}]}]} when is_binary(doc) -> {:halt, {:found, doc}}
          {:@, _, [{:moduledoc, _, [{:sigil_S, _, [{:<<>>, _, [doc]}, []]}]}]} when is_binary(doc) -> {:halt, {:found, doc}}
          {:@, _, [{:moduledoc, _, [false]}]} -> {:halt, {:found, false}}
          {:@, _, [{:moduledoc, _, [{:__block__, _, [false]}]}]} -> {:halt, {:found, false}}
          _ -> {:cont, nil}
        end
      end)

    case result do
      {:found, value} -> value
      nil -> nil
    end
  end

  defp extract_moduledoc_from_ast({:@, _, [{:moduledoc, _, [doc]}]}) when is_binary(doc), do: doc
  defp extract_moduledoc_from_ast({:@, _, [{:moduledoc, _, [{:__block__, _, [doc]}]}]}) when is_binary(doc), do: doc
  defp extract_moduledoc_from_ast(_), do: nil

  # ============================================================================
  # Function Extraction
  # ============================================================================

  @doc """
  Extract function definitions from AST.

  Walks with `Macro.traverse/4` so each function is tagged with the
  name of its enclosing module (pushed/popped on the stack by the
  same module-recognition logic used in `extract_modules/1`).
  Dedup is `{module, name, arity}` — identically-named functions in
  sibling modules of the same file no longer collapse.

  When a function is declared outside any module (unusual but
  possible at the top level of a script), the module name is
  `"Unknown"`.

  ## Quote-block templates

  `def`/`defmacro`/`defp` declarations that appear inside `quote do ... end`
  blocks (typically the body of `defmacro __using__/1`) are **templates**
  injected into consumers of `use Mod`, not owned functions of the
  surrounding module. Attributing them to the surrounding module
  overstates that module's surface area, inflates change_risk and
  god_modules scores, and (most visibly) flags the templates as dead
  code because nothing calls them on the defining module.

  This walker tracks `quote_depth` alongside the module stack: while
  `quote_depth > 0`, def/defmacro nodes are skipped from extraction.
  This is the universal "skip" half of the macro-injected-template fix
  (slice E3). The complementary "synthesize templates as members of
  every `use Mod` consumer" half is filed for a follow-up slice — it
  needs the use-graph the Pass 11 work produced.

  ## Generated definitions

  `defrecord`/`defrecordp` (bare or `Record.`-qualified) with a literal
  name yield one entry `name/0..2` of type `:defmacro`/`:defmacrop`.
  `defexception` yields `exception/1`, plus `message/1` when the field
  list contains `:message`. These entries carry `generated:` set to the
  definer; an explicit `def` of the same name and arity takes precedence.

  Definitions whose name is computed (`def unquote(name)(...)`, a
  `defrecord` with a non-literal name) are not listed here. See
  `extract_definitions/1`.
  """
  @spec extract_functions(Macro.t()) :: [Giulia.AST.Processor.function_info()]
  def extract_functions(ast) do
    {functions, _gaps} = extract_definitions(ast)
    functions
  end

  @doc """
  Extract function definitions together with definition gaps.

  A gap is a definition outside any `quote` whose name cannot be known
  from source: `def unquote(name)(...)` in any form (`:computed_def`), a
  `defrecord`/`defrecordp` whose name is not a literal atom
  (`:computed_record`), or a `defexception` whose field list is not a
  literal (`:computed_exception_fields`). A module with a gap defines
  functions that source analysis cannot enumerate.
  """
  @spec extract_definitions(Macro.t()) ::
          {[Giulia.AST.Processor.function_info()], [Giulia.AST.Processor.definition_gap()]}
  def extract_definitions(ast) do
    try do
      {_ast, {items, _stack, _quote_depth}} =
        Macro.traverse(
          ast,
          {[], [], 0},
          &function_traverse_pre/2,
          &function_traverse_post/2
        )

      {gaps, functions} =
        items
        |> Enum.reverse()
        |> mark_impl()
        |> Enum.split_with(&match?({:gap, _}, &1))

      {authored, generated} = Enum.split_with(functions, &(not Map.has_key?(&1, :generated)))

      funcs = merge_clauses(authored ++ generated)
      {funcs, Enum.map(gaps, fn {:gap, gap} -> gap end)}
    rescue
      _ -> {[], []}
    catch
      _, _ -> {[], []}
    end
  end

  # One entry per function, from its first clause, with the complexity of all.
  defp merge_clauses(clauses) do
    key = fn f -> {f.module, f.name, f.arity} end

    totals =
      Enum.reduce(clauses, %{}, fn f, acc ->
        Map.update(acc, key.(f), f.complexity, &(&1 + f.complexity))
      end)

    clauses
    |> Enum.uniq_by(key)
    |> Enum.map(&%{&1 | complexity: Map.fetch!(totals, key.(&1))})
  end

  defp function_traverse_pre({:quote, _meta, _args} = node, {funcs, stack, quote_depth}) do
    # Entering a quote block — every def/defmacro/defp inside is a template,
    # not an owned function of the surrounding module. Bump quote_depth.
    {node, {funcs, stack, quote_depth + 1}}
  end

  defp function_traverse_pre(node, {funcs, stack, quote_depth} = acc) do
    case safe_module_node_info(node) do
      {:ok, local_name, _line, _body, _impl_for} ->
        full_name = qualify(stack, local_name)
        {node, {funcs, [full_name | stack], quote_depth}}

      {:ok_multi, local_names, _line, _body, _impl_for} ->
        # Multi-type defimpl (`defimpl Proto, for: [T1, T2, T3]`) creates
        # N sibling impl modules sharing one body. Phase 1 (commit 4136844)
        # attributed the body's functions to the first sibling only, leaving
        # T2..TN with zero functions and therefore invisible to Pass 7's
        # `:protocol_impl` edge synthesis. Phase 2 fans out: push a tagged
        # `{:multi, [name1, name2, name3]}` so the function emitter below
        # produces one func record per sibling.
        full_names = Enum.map(local_names, &qualify(stack, &1))
        {node, {funcs, [{:multi, full_names} | stack], quote_depth}}

      :skip ->
        if quote_depth > 0 do
          # Inside a quote block: def/defmacro nodes are templates that
          # will be injected into consumers, not owned functions of the
          # surrounding module. Skip extraction (the "skip" half of the
          # macro-injected-template fix).
          {node, acc}
        else
          case safe_extract_function_info(node) do
            {:ok, infos} ->
              {node, {emit_definitions(infos, stack, funcs), stack, quote_depth}}

            {:gap, kind, line} ->
              gap = fn module -> {:gap, %{module: module, kind: kind, line: line}} end
              {node, {emit_with_module(stack, funcs, gap), stack, quote_depth}}

            {:impl, flag} ->
              marker = fn module -> {:impl, module, flag} end
              {node, {emit_with_module(stack, funcs, marker), stack, quote_depth}}

            :skip ->
              {node, acc}
          end
        end
    end
  end

  # `@impl true` / `@impl Mod` marks the next definition of the same module
  # as a behaviour callback (`impl: true`); `@impl false` marks nothing.
  # Pending marks are kept per module, for the siblings of a multi-type
  # `defimpl`. The markers are dropped from the result.
  defp mark_impl(items) do
    {marked, _pending} =
      Enum.flat_map_reduce(items, MapSet.new(), fn
        {:impl, module, true}, pending ->
          {[], MapSet.put(pending, module)}

        {:impl, module, false}, pending ->
          {[], MapSet.delete(pending, module)}

        %{module: module} = info, pending ->
          info =
            if MapSet.member?(pending, module), do: Map.put(info, :impl, true), else: info

          {[info], MapSet.delete(pending, module)}

        other, pending ->
          {[other], pending}
      end)

    marked
  end

  defp emit_definitions(infos, stack, funcs) do
    Enum.reduce(infos, funcs, fn info, acc ->
      emit_with_module(stack, acc, &Map.put(info, :module, &1))
    end)
  end

  # Attach the current module (or every sibling of a multi-type defimpl).
  defp emit_with_module(stack, acc, build) do
    case List.first(stack) do
      {:multi, names} -> Enum.reduce(names, acc, fn name, a -> [build.(name) | a] end)
      nil -> [build.("Unknown") | acc]
      name when is_binary(name) -> [build.(name) | acc]
    end
  end

  defp function_traverse_post({:quote, _meta, _args} = node, {funcs, stack, quote_depth}) do
    {node, {funcs, stack, max(quote_depth - 1, 0)}}
  end

  defp function_traverse_post(node, {funcs, stack, quote_depth}) do
    case safe_module_node_info(node) do
      {:ok, _, _, _, _} ->
        case stack do
          [_top | rest] -> {node, {funcs, rest, quote_depth}}
          [] -> {node, {funcs, [], quote_depth}}
        end

      {:ok_multi, _, _, _, _} ->
        case stack do
          [_top | rest] -> {node, {funcs, rest, quote_depth}}
          [] -> {node, {funcs, [], quote_depth}}
        end

      :skip ->
        {node, {funcs, stack, quote_depth}}
    end
  end

  # Safe wrapper that never crashes
  defp safe_extract_function_info(node) do
    try do
      extract_function_info(node)
    rescue
      _ -> :skip
    catch
      _, _ -> :skip
    end
  end

  @def_types [:def, :defp, :defmacro, :defmacrop, :defdelegate, :defguard, :defguardp]
  @record_types [:defrecord, :defrecordp]

  # def/defp/defmacro/defdelegate/defguard, with or without a `when` guard.
  # A head whose name is `unquote(...)` (or otherwise not a literal atom)
  # is a computed definition: reported as a gap, never as a function.
  defp extract_function_info({def_type, meta, [head | _]} = node) when def_type in @def_types do
    case def_head(head) do
      {:ok, name, args} ->
        info = build_function_info(name, args, def_type, meta)
        {:ok, [Map.put(info, :complexity, Complexity.definition_complexity(node))]}

      :computed ->
        {:gap, :computed_def, Keyword.get(meta, :line, 0)}
    end
  end

  defp extract_function_info({record_type, meta, [name | _]}) when record_type in @record_types do
    record_info(record_type, name, meta)
  end

  defp extract_function_info(
         {{:., _, [{:__aliases__, _, [:Record]}, record_type]}, meta, [name | _]}
       )
       when record_type in @record_types do
    record_info(record_type, name, meta)
  end

  defp extract_function_info({:defexception, meta, [fields]}) do
    exception = generated_info(:exception, 1, 1, :def, :defexception, meta)
    message = generated_info(:message, 1, 1, :def, :defexception, meta)

    case exception_field_names(unwrap_literal(fields)) do
      {:ok, names} ->
        if :message in names, do: {:ok, [exception, message]}, else: {:ok, [exception]}

      :computed ->
        {:gap, :computed_exception_fields, Keyword.get(meta, :line, 0)}
    end
  end

  defp extract_function_info({:@, _meta, [{:impl, _, [value]}]}) do
    {:impl, unwrap_literal(value) != false}
  end

  # Not a function definition
  defp extract_function_info(_), do: :skip

  defp def_head({:when, _, [inner | _]}), do: def_head(inner)
  defp def_head({:unquote, _, _}), do: :computed
  defp def_head({name, _, args}) when is_atom(name), do: {:ok, name, args}
  defp def_head(_), do: :computed

  defp record_info(record_type, name, meta) do
    case unwrap_literal(name) do
      atom when is_atom(atom) and not is_nil(atom) ->
        macro_type = if record_type == :defrecord, do: :defmacro, else: :defmacrop
        {:ok, [generated_info(atom, 2, 0, macro_type, record_type, meta)]}

      _ ->
        {:gap, :computed_record, Keyword.get(meta, :line, 0)}
    end
  end

  # `defexception [:a, :message]` or `defexception message: "x", code: 1`.
  defp exception_field_names(fields) when is_list(fields) do
    names =
      Enum.map(fields, fn
        {key, _default} -> unwrap_literal(key)
        field -> unwrap_literal(field)
      end)

    if Enum.all?(names, &is_atom/1), do: {:ok, names}, else: :computed
  end

  defp exception_field_names(_), do: :computed

  defp generated_info(name, arity, min_arity, type, definer, meta) do
    %{
      name: name,
      arity: arity,
      min_arity: min_arity,
      type: type,
      line: Keyword.get(meta, :line, 0),
      complexity: 0,
      generated: definer
    }
  end

  defp unwrap_literal({:__block__, _, [value]}), do: value
  defp unwrap_literal(value), do: value

  defp build_function_info(name, args, def_type, meta) do
    arity = if is_list(args), do: length(args), else: 0
    defaults = if is_list(args), do: count_default_args(args), else: 0

    %{
      name: name,
      arity: arity,
      min_arity: arity - defaults,
      type: def_type,
      line: Keyword.get(meta, :line, 0)
    }
  end

  # Count args shaped `{:\\, _, [var, default]}` — Elixir auto-generates a
  # function head for every arity from (length - defaults)..length.
  defp count_default_args(args) do
    Enum.count(args, fn
      {:\\, _, _} -> true
      _ -> false
    end)
  end

  # ============================================================================
  # Import / Alias / Use / Require Extraction
  # ============================================================================

  @doc """
  Extract imports, aliases, uses, and requires from AST.
  """
  @spec extract_imports(Macro.t()) :: [Giulia.AST.Processor.import_info()]
  def extract_imports(ast) do
    try do
      {_ast, imports} = Macro.prewalk(ast, [], fn node, acc ->
        case safe_extract_import_info(node) do
          {:ok, import_info} -> {node, [import_info | acc]}
          {:ok_multi, entries} -> {node, Enum.reverse(entries) ++ acc}
          :skip -> {node, acc}
        end
      end)

      Enum.reverse(imports)
    rescue
      _ -> []
    catch
      _, _ -> []
    end
  end

  @doc """
  Directive info for a single `alias`/`import`/`use`/`require` node, in the
  same shape as `extract_imports/1` entries (`{:ok_multi, entries}` for
  `alias A.{B, C}`). Used by the knowledge-graph builder to track lexical
  scope while it walks a file.
  """
  @spec directive_info(Macro.t()) ::
          {:ok, Giulia.AST.Processor.import_info()}
          | {:ok_multi, [Giulia.AST.Processor.import_info()]}
          | :skip
  def directive_info(node), do: safe_extract_import_info(node)

  # Safe wrapper that never crashes
  defp safe_extract_import_info(node) do
    try do
      case extract_import_info(node) do
        {:ok_multi, entries} -> {:ok_multi, entries}
        other -> other
      end
    rescue
      _ -> :skip
    catch
      _, _ -> :skip
    end
  end

  # Multi-module: alias Giulia.Core.{ProjectContext, PathMapper, PathSandbox}
  defp extract_import_info({directive, meta, [{{:., _, [{:__aliases__, _, base_parts}, :{}]}, _, children}]})
       when directive in [:import, :alias, :use, :require] do
    base = base_parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")
    line = Keyword.get(meta, :line, 0)

    entries = Enum.reject(Enum.map(children, fn
      {:__aliases__, _, parts} when is_list(parts) ->
        child = parts |> Enum.map(&safe_part_to_string/1) |> Enum.join(".")
        %{type: directive, module: "#{base}.#{child}", line: line}
      _ ->
        nil
    end), &is_nil/1)

    {:ok_multi, entries}
  end

  # @behaviour Some.Behaviour — a hard dependency. Kept distinct
  # from `use`: it declares callbacks, it injects nothing.
  defp extract_import_info({:@, meta, [{:behaviour, _, [{:__aliases__, _, parts}]}]})
       when is_list(parts) do
    {:ok, %{
      type: :behaviour,
      module: parts |> Enum.map(&safe_part_to_string/1) |> Enum.join("."),
      line: Keyword.get(meta, :line, 0)
    }}
  end

  # @behaviour with atom module (e.g. @behaviour :gen_server). Sourceror
  # wraps the atom literal as `{:__block__, _, [atom]}`.
  defp extract_import_info({:@, meta, [{:behaviour, _, [{:__block__, _, [module_atom]}]}]})
       when is_atom(module_atom) do
    extract_import_info({:@, meta, [{:behaviour, [], [module_atom]}]})
  end

  defp extract_import_info({:@, meta, [{:behaviour, _, [module_atom]}]})
       when is_atom(module_atom) do
    {:ok, %{
      type: :behaviour,
      module: Atom.to_string(module_atom),
      line: Keyword.get(meta, :line, 0)
    }}
  end

  # Standard: import Foo.Bar
  defp extract_import_info({directive, meta, [{:__aliases__, _, parts} | rest]})
       when directive in [:import, :alias, :use, :require] and is_list(parts) do
    {:ok,
     Map.merge(
       %{
         type: directive,
         module: parts |> Enum.map(&safe_part_to_string/1) |> Enum.join("."),
         line: Keyword.get(meta, :line, 0)
       },
       directive_options(directive, rest)
     )}
  end

  # Atom module as Sourceror emits it: import :math. The literal is
  # wrapped as `{:__block__, _, [atom]}`.
  defp extract_import_info({directive, meta, [{:__block__, _, [module_atom]} | rest]})
       when directive in [:import, :alias, :use, :require] and is_atom(module_atom) and
              not is_nil(module_atom) do
    extract_import_info({directive, meta, [module_atom | rest]})
  end

  # Atom module: use :logger
  defp extract_import_info({directive, meta, [module_atom | rest]})
       when directive in [:import, :alias, :use, :require] and is_atom(module_atom) do
    {:ok,
     Map.merge(
       %{
         type: directive,
         module: Atom.to_string(module_atom),
         line: Keyword.get(meta, :line, 0)
       },
       directive_options(directive, rest)
     )}
  end

  # Not an import directive
  defp extract_import_info(_), do: :skip

  # Options kept per directive, in JSON-safe form:
  #   import  — only:/except: as ["name/arity", ...], or "functions" |
  #             "macros" | "sigils"; "unresolved" when not a literal
  #   alias, require — as: the alias name; "unresolved" when not literal
  #   use     — opts: the option expression as source text
  # Keys are present only when the directive carries the option.
  defp directive_options(directive, [opts | _]) do
    pairs =
      case unwrap_literal(opts) do
        list when is_list(list) -> Enum.map(list, fn {k, v} -> {unwrap_literal(k), v} end)
        _ -> :not_keyword
      end

    directive_options_from(directive, pairs, opts)
  rescue
    _ -> directive_unresolved(directive)
  end

  defp directive_options(_directive, []), do: %{}

  defp directive_options_from(:use, _pairs, opts), do: %{opts: Sourceror.to_string(opts)}
  defp directive_options_from(directive, :not_keyword, _opts), do: directive_unresolved(directive)

  defp directive_options_from(:import, pairs, _opts) do
    pairs
    |> Enum.filter(fn {k, _} -> k in [:only, :except] end)
    |> Map.new(fn {k, v} -> {k, import_selector(unwrap_literal(v))} end)
  end

  defp directive_options_from(directive, pairs, _opts) when directive in [:alias, :require] do
    case List.keyfind(pairs, :as, 0) do
      {:as, {:__aliases__, _, [part]}} when is_atom(part) -> %{as: Atom.to_string(part)}
      {:as, _} -> %{as: "unresolved"}
      nil -> %{}
    end
  end

  defp directive_unresolved(:import), do: %{only: "unresolved"}
  defp directive_unresolved(:use), do: %{opts: "unresolved"}
  defp directive_unresolved(_), do: %{as: "unresolved"}

  defp import_selector(kind) when kind in [:functions, :macros, :sigils], do: Atom.to_string(kind)

  defp import_selector(list) when is_list(list) do
    entries =
      Enum.map(list, fn
        {name, arity} -> {unwrap_literal(name), unwrap_literal(arity)}
        _ -> :invalid
      end)

    if Enum.all?(entries, &match?({n, a} when is_atom(n) and is_integer(a), &1)) do
      Enum.map(entries, fn {n, a} -> "#{n}/#{a}" end)
    else
      "unresolved"
    end
  end

  defp import_selector(_), do: "unresolved"

  # ============================================================================
  # Type Extraction (@type, @typep, @opaque)
  # ============================================================================

  @doc """
  Extract type definitions from AST.
  """
  @spec extract_types(Macro.t()) :: [Giulia.AST.Processor.type_info()]
  def extract_types(ast) do
    try do
      {_ast, types} = Macro.prewalk(ast, [], fn node, acc ->
        case extract_type_info(node) do
          {:ok, type_info} -> {node, [type_info | acc]}
          :skip -> {node, acc}
        end
      end)

      Enum.reverse(types)
    rescue
      _ -> []
    catch
      _, _ -> []
    end
  end

  # @type name :: definition
  defp extract_type_info({:@, meta, [{type_kind, _, [{:"::", _, [{name, _, args}, _definition]}]}]})
       when type_kind in [:type, :typep, :opaque] and is_atom(name) do
    arity = if is_list(args), do: length(args), else: 0
    {:ok, %{
      name: name,
      arity: arity,
      visibility: type_kind,
      line: Keyword.get(meta, :line, 0),
      definition: ""
    }}
  end

  # @type name (no args)
  defp extract_type_info({:@, meta, [{type_kind, _, [{:"::", _, [{name, _, nil}, _definition]}]}]})
       when type_kind in [:type, :typep, :opaque] and is_atom(name) do
    {:ok, %{
      name: name,
      arity: 0,
      visibility: type_kind,
      line: Keyword.get(meta, :line, 0),
      definition: ""
    }}
  end

  defp extract_type_info(_), do: :skip

  # ============================================================================
  # Spec Extraction (@spec)
  # ============================================================================

  @doc """
  Extract @spec definitions from AST.
  """
  @spec extract_specs(Macro.t()) :: [Giulia.AST.Processor.spec_info()]
  def extract_specs(ast) do
    try do
      {_ast, specs} = Macro.prewalk(ast, [], fn node, acc ->
        case extract_spec_info(node) do
          {:ok, spec_info} -> {node, [spec_info | acc]}
          :skip -> {node, acc}
        end
      end)

      Enum.reverse(specs)
    rescue
      _ -> []
    catch
      _, _ -> []
    end
  end

  # @spec function_name(args) :: return_type
  defp extract_spec_info({:@, meta, [{:spec, _, [{:"::", _, [{name, _, args}, _return]} = spec_ast]}]})
       when is_atom(name) do
    arity = if is_list(args), do: length(args), else: 0
    {:ok, %{
      function: name,
      arity: arity,
      spec: Macro.to_string(spec_ast),
      line: Keyword.get(meta, :line, 0)
    }}
  end

  # @spec with when clause
  defp extract_spec_info({:@, meta, [{:spec, _, [{:when, _, [{:"::", _, [{name, _, args}, _return]} = spec_ast | when_clauses]}]}]})
       when is_atom(name) do
    arity = if is_list(args), do: length(args), else: 0
    {:ok, %{
      function: name,
      arity: arity,
      spec: Macro.to_string({:when, [], [spec_ast | when_clauses]}),
      line: Keyword.get(meta, :line, 0)
    }}
  end

  defp extract_spec_info(_), do: :skip

  # ============================================================================
  # Callback Extraction (@callback)
  # ============================================================================

  @doc """
  Extract @callback definitions from AST.
  Tags each callback with `optional: true/false` based on `@optional_callbacks`,
  and with `module`, the module that declares it (`nil` outside any module).
  """
  @spec extract_callbacks(Macro.t()) :: [Giulia.AST.Processor.callback_info()]
  def extract_callbacks(ast) do
    try do
      optional_set = extract_optional_callbacks(ast)

      {_ast, {callbacks, _stack}} =
        Macro.traverse(ast, {[], []}, &callback_traverse_pre/2, &callback_traverse_post/2)

      callbacks
      |> Enum.reverse()
      |> Enum.map(fn cb ->
        Map.put(cb, :optional, MapSet.member?(optional_set, {cb.function, cb.arity}))
      end)
    rescue
      _ -> []
    catch
      _, _ -> []
    end
  end

  @doc """
  Extract `@optional_callbacks` attribute from AST.
  Returns a MapSet of `{function_name, arity}` tuples.
  """
  @spec extract_optional_callbacks(Macro.t()) :: MapSet.t({atom(), non_neg_integer()})
  def extract_optional_callbacks(ast) do
    try do
      {_ast, optionals} = Macro.prewalk(ast, [], fn node, acc ->
        case node do
          # @optional_callbacks [func: arity, ...] — keyword list
          {:@, _, [{:optional_callbacks, _, [items]}]} when is_list(items) ->
            pairs = extract_optional_pairs(items)
            {node, pairs ++ acc}

          # Sourceror wraps the list: @optional_callbacks [{:__block__, _, [...]}]
          {:@, _, [{:optional_callbacks, _, [{:__block__, _, [items]}]}]} when is_list(items) ->
            pairs = extract_optional_pairs(items)
            {node, pairs ++ acc}

          _ ->
            {node, acc}
        end
      end)

      MapSet.new(optionals)
    rescue
      _ -> MapSet.new()
    catch
      _, _ -> MapSet.new()
    end
  end

  # Parse optional callback entries from various AST shapes
  defp extract_optional_pairs(items) when is_list(items) do
    Enum.flat_map(items, fn
      # Keyword: [func_name: arity] — standard AST
      {name, arity} when is_atom(name) and is_integer(arity) ->
        [{name, arity}]

      # Sourceror wraps integer in __block__: {name, {:__block__, _, [arity]}}
      {name, {:__block__, _, [arity]}} when is_atom(name) and is_integer(arity) ->
        [{name, arity}]

      # Sourceror wraps atom key: {{:__block__, _, [name]}, {:__block__, _, [arity]}}
      {{:__block__, _, [name]}, {:__block__, _, [arity]}} when is_atom(name) and is_integer(arity) ->
        [{name, arity}]

      # Tuple form: {:func_name, arity}
      {:__block__, _, [{name, arity}]} when is_atom(name) and is_integer(arity) ->
        [{name, arity}]

      _ ->
        []
    end)
  end

  defp extract_optional_pairs(_), do: []

  defp callback_traverse_pre(node, {callbacks, stack}) do
    case safe_module_node_info(node) do
      {:ok, local_name, _line, _body, _impl_for} ->
        {node, {callbacks, [qualify(stack, local_name) | stack]}}

      {:ok_multi, local_names, _line, _body, _impl_for} ->
        {node, {callbacks, [qualify(stack, List.first(local_names)) | stack]}}

      :skip ->
        case extract_callback_info(node) do
          {:ok, info} -> {node, {[Map.put(info, :module, List.first(stack)) | callbacks], stack}}
          :skip -> {node, {callbacks, stack}}
        end
    end
  end

  defp callback_traverse_post(node, {callbacks, stack}) do
    case safe_module_node_info(node) do
      :skip -> {node, {callbacks, stack}}
      _ -> {node, {callbacks, Enum.drop(stack, 1)}}
    end
  end

  # @callback name(args) :: return_type when var: type — the `when` form
  # wraps the plain spec.
  defp extract_callback_info(
         {:@, meta, [{:callback, cb_meta, [{:when, _, [{:"::", _, _} = spec, _guards]}]}]}
       ) do
    extract_callback_info({:@, meta, [{:callback, cb_meta, [spec]}]})
  end

  # @callback function_name(args) :: return_type
  defp extract_callback_info({:@, meta, [{:callback, _, [{:"::", _, [{name, _, args}, _return]}]}]})
       when is_atom(name) do
    arity = if is_list(args), do: length(args), else: 0
    {:ok, %{
      function: name,
      arity: arity,
      spec: "",
      line: Keyword.get(meta, :line, 0)
    }}
  end

  defp extract_callback_info(_), do: :skip

  # ============================================================================
  # Struct Extraction (defstruct)
  # ============================================================================

  @doc """
  Extract defstruct definitions from AST.
  """
  @spec extract_structs(Macro.t()) :: [Giulia.AST.Processor.struct_info()]
  def extract_structs(ast) do
    try do
      # Module context as a stack: a nested `defmodule Inner` inside `Outer`
      # is `Outer.Inner`, and a `defstruct` after it belongs to `Outer` again.
      {_ast, {_stack, structs}} =
        Macro.traverse(ast, {[], []}, &struct_traverse_pre/2, &struct_traverse_post/2)

      Enum.reverse(structs)
    rescue
      _ -> []
    catch
      _, _ -> []
    end
  end

  defp struct_traverse_pre(node, {stack, acc}) do
    case safe_module_node_info(node) do
      {:ok, local_name, _line, _body, _impl_for} ->
        {node, {[qualify(stack, local_name) | stack], acc}}

      {:ok_multi, [local_name | _], _line, _body, _impl_for} ->
        {node, {[qualify(stack, local_name) | stack], acc}}

      :skip ->
        case struct_fields(node) do
          {:ok, fields, meta} ->
            struct_info = %{
              module: List.first(stack, "Unknown"),
              fields: extract_struct_fields(fields),
              line: Keyword.get(meta, :line, 0)
            }

            {node, {stack, [struct_info | acc]}}

          :skip ->
            {node, {stack, acc}}
        end
    end
  end

  defp struct_traverse_post(node, {stack, acc}) do
    case safe_module_node_info(node) do
      :skip -> {node, {stack, acc}}
      _module_node -> {node, {Enum.drop(stack, 1), acc}}
    end
  end

  # defstruct with a keyword list (standard AST) or Sourceror's __block__ wrapper
  defp struct_fields({:defstruct, meta, [fields]}) when is_list(fields), do: {:ok, fields, meta}

  defp struct_fields({:defstruct, meta, [{:__block__, _, [fields]}]}) when is_list(fields),
    do: {:ok, fields, meta}

  defp struct_fields(_node), do: :skip

  defp extract_struct_fields(fields) when is_list(fields) do
    Enum.filter(Enum.map(fields, fn
      # Standard keyword: {key, default}
      {key, _default} when is_atom(key) -> key
      # Simple atom field
      key when is_atom(key) -> key
      # Sourceror wrapped atom: {:__block__, _, [atom]}
      {:__block__, _, [key]} when is_atom(key) -> key
      # Sourceror wrapped keyword: {{:__block__, _, [key]}, _default}
      {{:__block__, _, [key]}, _default} when is_atom(key) -> key
      _ -> :unknown
    end), &(&1 != :unknown))
  end

  defp extract_struct_fields(_), do: []

  # ============================================================================
  # Doc Extraction (@doc, @moduledoc)
  # ============================================================================

  @doc """
  Extract @doc definitions from AST.
  Links docs to following function definitions.
  """
  @spec extract_docs(Macro.t()) :: [Giulia.AST.Processor.doc_info()]
  def extract_docs(ast) do
    try do
      # First pass: collect all @doc positions and their content
      {_ast, doc_entries} = Macro.prewalk(ast, [], fn node, acc ->
        case node do
          {:@, meta, [{:doc, _, [doc_content]}]} when is_binary(doc_content) ->
            entry = %{line: Keyword.get(meta, :line, 0), doc: doc_content}
            {node, [entry | acc]}

          {:@, meta, [{:doc, _, [{:sigil_S, _, [{:<<>>, _, [doc_content]}, []]}]}]} when is_binary(doc_content) ->
            entry = %{line: Keyword.get(meta, :line, 0), doc: doc_content}
            {node, [entry | acc]}

          # Handle heredoc style @doc """..."""
          {:@, meta, [{:doc, _, [{:__block__, _, [doc_content]}]}]} when is_binary(doc_content) ->
            entry = %{line: Keyword.get(meta, :line, 0), doc: doc_content}
            {node, [entry | acc]}

          _ ->
            {node, acc}
        end
      end)

      # Second pass: collect functions
      functions = extract_functions(ast)

      # Match docs to functions (doc should be immediately before function)
      doc_entries
      |> Enum.reverse()
      |> Enum.map(fn %{line: doc_line, doc: doc_content} ->
        # Find function that follows this doc (within 10 lines)
        matching_func = Enum.find(functions, fn func ->
          func.line > doc_line and func.line <= doc_line + 10
        end)

        case matching_func do
          nil -> nil
          func -> %{
            function: func.name,
            arity: func.arity,
            doc: doc_content,
            line: doc_line
          }
        end
      end)
      |> Enum.filter(&(&1 != nil))
    rescue
      _ -> []
    catch
      _, _ -> []
    end
  end

  @doc """
  Extract @moduledoc from a module.
  """
  @spec extract_moduledoc(Macro.t()) :: String.t() | false | nil
  def extract_moduledoc(ast) do
    try do
      {_ast, moduledoc} = Macro.prewalk(ast, nil, fn node, acc ->
        case node do
          {:@, _, [{:moduledoc, _, [doc_content]}]} when is_binary(doc_content) ->
            {node, doc_content}

          # Sourceror wraps heredoc strings in {:__block__, _, [string]}
          {:@, _, [{:moduledoc, _, [{:__block__, _, [doc_content]}]}]} when is_binary(doc_content) ->
            {node, doc_content}

          {:@, _, [{:moduledoc, _, [{:sigil_S, _, [{:<<>>, _, [doc_content]}, []]}]}]} when is_binary(doc_content) ->
            {node, doc_content}

          {:@, _, [{:moduledoc, _, [false]}]} ->
            {node, false}

          # Sourceror wraps false in {:__block__, _, [false]}
          {:@, _, [{:moduledoc, _, [{:__block__, _, [false]}]}]} ->
            {node, false}

          _ ->
            {node, acc}
        end
      end)

      moduledoc
    rescue
      _ -> nil
    catch
      _, _ -> nil
    end
  end

  # ============================================================================
  # Private Helpers
  # ============================================================================

  # Safely convert AST alias parts to strings.
  # Handles {:__MODULE__, meta, nil} and other compile-time macros.
  defp safe_part_to_string(part) when is_atom(part), do: Atom.to_string(part)
  defp safe_part_to_string({:__MODULE__, _, _}), do: "__MODULE__"
  defp safe_part_to_string({:__ENV__, _, _}), do: "__ENV__"
  defp safe_part_to_string({:__DIR__, _, _}), do: "__DIR__"
  defp safe_part_to_string({:__CALLER__, _, _}), do: "__CALLER__"
  defp safe_part_to_string({atom, _, _}) when is_atom(atom), do: Atom.to_string(atom)
  defp safe_part_to_string(other), do: inspect(other)
end
