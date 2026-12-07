defmodule Giulia.Knowledge.UndefinedCalls.Scope do
  @moduledoc """
  What each module of a file defines, for undefined-call checking from
  source.

  Every module's entry lists its definitions as `{name, arity} =>
  :public | :private` (a default-argument function is listed at every
  arity it accepts) and its gaps: causes that can define functions source
  analysis does not enumerate.

  Definitions come from `Giulia.AST.Extraction.extract_definitions/1`
  (including `defrecord` and `defexception` functions), plus the
  functions the compiler adds:

    * every module: `__info__/1`, `module_info/0,1`;
    * `defstruct`/`defexception`: `__struct__/0,1`;
    * `defprotocol`: `__protocol__/1`, `impl_for/1`, `impl_for!/1`;
    * `defimpl`: `__impl__/1`;
    * `@callback`/`@macrocallback`: `behaviour_info/1`.

  Gaps are `%{cause, subject}`: `"use"` and `"before_compile"` with the
  module named, and `"computed_def"`, `"computed_record"`,
  `"computed_exception_fields"` for definitions whose name is computed.
  """

  alias Giulia.AST.Extraction
  alias Giulia.Knowledge.UndefinedCalls.Walker

  @type gap :: %{cause: String.t(), subject: String.t()}
  @type entry :: %{
          defs: %{{atom(), non_neg_integer()} => :public | :private},
          gaps: [gap()]
        }

  @public_types [:def, :defmacro, :defguard, :defdelegate]

  @doc """
  The definition table of one parsed file, given the module facts its
  `Walker.walk/1` collected.
  """
  @spec definitions(Macro.t(), %{String.t() => Walker.module_facts()}) :: %{String.t() => entry()}
  def definitions(ast, module_facts) do
    {functions, gaps} = Extraction.extract_definitions(ast)

    names = Enum.map(Extraction.extract_modules(ast), & &1.name) ++ Map.keys(module_facts)
    table = Map.new(names, &{&1, empty_entry()})

    table = Enum.reduce(functions, table, &add_function/2)

    table =
      Enum.reduce(gaps, table, fn gap, acc ->
        add_gap(acc, gap.module, %{cause: Atom.to_string(gap.kind), subject: gap.module})
      end)

    Enum.reduce(module_facts, table, &add_facts/2)
  end

  @doc "Merge two definition tables (a module may span files)."
  @spec merge(%{String.t() => entry()}, %{String.t() => entry()}) :: %{String.t() => entry()}
  def merge(a, b) do
    Map.merge(a, b, fn _module, x, y ->
      %{
        defs: Map.merge(x.defs, y.defs, fn _k, v1, v2 -> stronger(v1, v2) end),
        gaps: Enum.uniq(x.gaps ++ y.gaps)
      }
    end)
  end

  @doc """
  Add function definitions (`Giulia.AST.Extraction` function maps, each
  with its `:module`) to a definition table.
  """
  @spec add_functions(%{String.t() => entry()}, [map()]) :: %{String.t() => entry()}
  def add_functions(table, functions), do: Enum.reduce(functions, table, &add_function/2)

  @doc "Replace one gap of `module` by `replacement` gaps (absent gaps are only added)."
  @spec replace_gap(%{String.t() => entry()}, String.t(), gap(), [gap()]) :: %{
          String.t() => entry()
        }
  def replace_gap(table, module, gap, replacement) do
    Map.update(table, module, %{empty_entry() | gaps: replacement}, fn entry ->
      %{entry | gaps: Enum.uniq(List.delete(entry.gaps, gap) ++ replacement)}
    end)
  end

  defp empty_entry do
    %{
      defs: Map.new([{:__info__, 1}, {:module_info, 0}, {:module_info, 1}], &{&1, :public}),
      gaps: []
    }
  end

  defp add_function(func, table) do
    visibility = if func.type in @public_types, do: :public, else: :private
    min_arity = Map.get(func, :min_arity, func.arity)
    signatures = for arity <- min_arity..func.arity//1, do: {func.name, arity}
    add_defs(table, func.module, signatures, visibility)
  end

  defp add_facts({module, facts}, table) do
    table
    |> add_defs(
      module,
      if(facts.struct, do: [{:__struct__, 0}, {:__struct__, 1}], else: []),
      :public
    )
    |> add_defs(
      module,
      if(:defprotocol in facts.kinds,
        do: [{:__protocol__, 1}, {:impl_for, 1}, {:impl_for!, 1}],
        else: []
      ),
      :public
    )
    |> add_defs(module, if(:defimpl in facts.kinds, do: [{:__impl__, 1}], else: []), :public)
    |> add_defs(module, if(facts.callbacks, do: [{:behaviour_info, 1}], else: []), :public)
    |> add_gaps(module, Enum.map(facts.uses, &%{cause: "use", subject: &1}))
    |> add_gaps(module, Enum.map(facts.before_compile, &%{cause: "before_compile", subject: &1}))
  end

  defp add_defs(table, _module, [], _visibility), do: table

  defp add_defs(table, module, signatures, visibility) do
    Map.update(table, module, add_signatures(empty_entry(), signatures, visibility), fn entry ->
      add_signatures(entry, signatures, visibility)
    end)
  end

  defp add_signatures(entry, signatures, visibility) do
    defs =
      Enum.reduce(signatures, entry.defs, fn sig, acc ->
        Map.update(acc, sig, visibility, &stronger(&1, visibility))
      end)

    %{entry | defs: defs}
  end

  defp add_gaps(table, module, gaps), do: Enum.reduce(gaps, table, &add_gap(&2, module, &1))

  defp add_gap(table, module, gap) do
    Map.update(table, module, %{empty_entry() | gaps: [gap]}, fn entry ->
      %{entry | gaps: Enum.uniq(entry.gaps ++ [gap])}
    end)
  end

  defp stronger(:public, _), do: :public
  defp stronger(_, :public), do: :public
  defp stronger(v, _), do: v
end
