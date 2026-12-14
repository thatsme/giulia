defmodule Giulia.Knowledge.UndefinedCalls.Expansions do
  @moduledoc """
  Project-wide resolution of `use` and `@before_compile` for
  undefined-call checking.

  Each used module is expanded once (with the options of its first `use`
  site) into a flat result: the imports it brings into the using module's
  scope, the functions it defines there, and its gaps. Nested `use` is
  followed recursively, with a cycle guard.

    * A project module contributes its `__using__` quote bodies; an
      `ExUnit.CaseTemplate` contributes `use ExUnit.Case` plus its `using`
      blocks. A project module with no readable `__using__` leaves a
      `use` gap.
    * An Elixir/OTP module is expanded through
      `Giulia.Knowledge.UndefinedCalls.Using.expand_stdlib/2`. A failed
      expansion (raise, throw, exit, timeout) is a `use_expansion_failed`
      gap naming the failure; the module is reported incomplete, never
      skipped silently.
    * A dependency module read from source
      (`Giulia.Knowledge.UndefinedCalls.Dependencies`) is in `facts` like
      a project module and contributes its `__using__` quote bodies the
      same way. Any other module is not expanded: a `use` gap.

  `@before_compile B` adds the definitions of B's `__before_compile__`
  quote bodies when B is in the project; an Elixir/OTP hook adds nothing
  (ExUnit's injects only `__ex_unit__`; GenServer's adds a default
  `init/1` only to a module that lacks one, which the compiler warns
  about); any other hook is a gap.

  Aliases a `use` introduces are not applied: a remote call through such an
  alias is treated as a call outside the project.
  """

  alias Giulia.Knowledge.UndefinedCalls.Scope
  alias Giulia.Knowledge.UndefinedCalls.Using

  @type gap :: Scope.gap()
  @type flat :: %{imports: [map()], defs: [map()], gaps: [gap()]}
  @type result :: {:ok, flat()} | {:error, gap()}
  @type t :: %{optional(String.t() | {:before_compile, String.t()}) => result()}

  @doc """
  Expand every module in `roots` (and what they use in turn); a root
  `{:before_compile, hook}` resolves that hook. `facts` are the walker's
  per-module facts merged over the project, `use_opts` the option source
  of the first `use` of each module, `expander` the function expanding an
  Elixir/OTP `use` (`Using.expand_stdlib/3`) and `timeout` its limit in ms.
  """
  @spec build(
          [String.t() | {:before_compile, String.t()}],
          map(),
          map(),
          (String.t(), String.t() | nil, non_neg_integer() -> term()),
          non_neg_integer()
        ) :: t()
  def build(roots, facts, use_opts, expander, timeout) do
    env = %{facts: facts, use_opts: use_opts, expander: expander, timeout: timeout}

    Enum.reduce(Enum.uniq(roots), %{}, fn name, cache ->
      {_result, cache} = expand(name, env, cache, MapSet.new())
      cache
    end)
  end

  @doc """
  Apply the expansions to the definition table: each module gains the
  definitions of what it uses and of its project `@before_compile` hooks;
  the placeholder `use`/`before_compile` gaps are replaced by what the
  expansion could not resolve.
  """
  @spec apply_to_definitions(%{String.t() => Scope.entry()}, map(), t()) :: %{
          String.t() => Scope.entry()
        }
  def apply_to_definitions(project, facts, expansions) do
    Enum.reduce(facts, project, fn {module, f}, table ->
      table =
        Enum.reduce(f.uses, table, fn used, acc ->
          apply_result(acc, module, %{cause: "use", subject: used}, Map.get(expansions, used))
        end)

      Enum.reduce(f.before_compile, table, fn hook, acc ->
        result = Map.get(expansions, {:before_compile, hook})
        apply_result(acc, module, %{cause: "before_compile", subject: hook}, result)
      end)
    end)
  end

  @doc """
  Imports and gaps that the `use` directives in a scope bring into
  `module`'s lexical scope. `__MODULE__`-relative imports name `module`.
  """
  @spec lexical(t(), [String.t()], String.t() | nil) :: %{imports: [map()], gaps: [gap()]}
  def lexical(expansions, uses, module) do
    Enum.reduce(uses, %{imports: [], gaps: []}, fn used, acc ->
      case Map.get(expansions, used) do
        {:ok, flat} ->
          imports = Enum.map(flat.imports, &relative_to(&1, module))
          %{acc | imports: acc.imports ++ imports, gaps: acc.gaps ++ flat.gaps}

        {:error, gap} ->
          %{acc | gaps: acc.gaps ++ [gap]}

        nil ->
          %{acc | gaps: acc.gaps ++ [%{cause: "use", subject: used}]}
      end
    end)
  end

  @doc "Every module named by an import in the expansions."
  @spec imported_modules(t()) :: [String.t()]
  def imported_modules(expansions) do
    for {_key, {:ok, flat}} <- expansions, spec <- flat.imports, uniq: true, do: spec.module
  end

  defp apply_result(table, module, placeholder, {:ok, flat}) do
    defs = Enum.map(flat.defs, &Map.put(&1, :module, module))

    table
    |> Scope.add_functions(defs)
    |> Scope.replace_gap(module, placeholder, flat.gaps)
  end

  defp apply_result(table, module, placeholder, {:error, gap}),
    do: Scope.replace_gap(table, module, placeholder, [gap])

  defp apply_result(table, _module, _placeholder, nil), do: table

  defp relative_to(%{module: "__MODULE__" <> rest} = spec, module) when is_binary(module),
    do: %{spec | module: module <> rest}

  defp relative_to(spec, _module), do: spec

  # ----------------------------------------------------------------------------

  defp expand(key, env, cache, visiting) do
    cond do
      Map.has_key?(cache, key) ->
        {Map.fetch!(cache, key), cache}

      MapSet.member?(visiting, key) ->
        {{:ok, empty()}, cache}

      true ->
        {result, cache} = do_expand(key, env, cache, MapSet.put(visiting, key))
        {result, Map.put(cache, key, result)}
    end
  end

  defp do_expand({:before_compile, hook}, env, cache, visiting) do
    case Map.fetch(env.facts, hook) do
      {:ok, %{before_compile_defs: []}} ->
        {{:error, %{cause: "before_compile", subject: hook}}, cache}

      {:ok, f} ->
        flatten(Using.merge(f.before_compile_defs), env, cache, visiting)

      :error ->
        case Using.trusted_module(hook) do
          {:ok, _} -> {{:ok, empty()}, cache}
          :not_trusted -> {{:error, %{cause: "before_compile", subject: hook}}, cache}
        end
    end
  end

  defp do_expand(name, env, cache, visiting) do
    case Map.fetch(env.facts, name) do
      {:ok, f} ->
        project_expansion(name, f, env, cache, visiting)

      :error ->
        case env.expander.(name, Map.get(env.use_opts, name), env.timeout) do
          {:ok, contribution} ->
            flatten(contribution, env, cache, visiting)

          {:error, reason} ->
            {{:error, %{cause: "use_expansion_failed", subject: "#{name} (#{reason})"}}, cache}

          :not_trusted ->
            {{:error, %{cause: "use", subject: name}}, cache}
        end
    end
  end

  defp project_expansion(name, f, env, cache, visiting) do
    template? = "ExUnit.CaseTemplate" in f.uses

    contributions =
      if template? do
        [%{Using.empty() | directives: [%{type: :use, module: "ExUnit.Case", line: 0}]}] ++
          f.template_using
      else
        f.using
      end

    unreadable =
      if f.using_quoteless or contributions == [],
        do: [%{cause: "use", subject: name}],
        else: []

    {result, cache} = flatten(Using.merge(contributions), env, cache, visiting)
    {add_gaps(result, unreadable), cache}
  end

  defp flatten(contribution, env, cache, visiting) do
    acc = %{imports: [], defs: contribution.defs, gaps: contribution.gaps}

    {acc, cache} =
      Enum.reduce(contribution.directives, {acc, cache}, fn
        %{type: :import} = info, {acc, cache} ->
          spec = %{
            module: info.module,
            only: Map.get(info, :only),
            except: Map.get(info, :except)
          }

          {%{acc | imports: acc.imports ++ [spec]}, cache}

        %{type: :use, module: used}, {acc, cache} ->
          {result, cache} = expand(used, env, cache, visiting)
          {merge_result(acc, result), cache}

        _alias_or_require, state ->
          state
      end)

    Enum.reduce(contribution.before_compile, {{:ok, acc}, cache}, fn hook, {{:ok, acc}, cache} ->
      {result, cache} = expand({:before_compile, hook}, env, cache, visiting)
      {{:ok, merge_result(acc, result)}, cache}
    end)
  end

  defp merge_result(acc, {:ok, flat}),
    do: %{
      imports: acc.imports ++ flat.imports,
      defs: acc.defs ++ flat.defs,
      gaps: acc.gaps ++ flat.gaps
    }

  defp merge_result(acc, {:error, gap}), do: %{acc | gaps: acc.gaps ++ [gap]}

  defp add_gaps({:ok, flat}, gaps), do: {:ok, %{flat | gaps: Enum.uniq(flat.gaps ++ gaps)}}
  defp add_gaps(error, _gaps), do: error

  defp empty, do: %{imports: [], defs: [], gaps: []}
end
