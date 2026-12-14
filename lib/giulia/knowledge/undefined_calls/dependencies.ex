defmodule Giulia.Knowledge.UndefinedCalls.Dependencies do
  @moduledoc """
  Dependency modules read from source, for undefined-call checking.

  A `use` or `import` of a module that is neither in the project nor in
  Elixir/OTP names a dependency. Its source is looked up in the project's
  own dependency folder (`root/1`), so the versions are those of the
  project's lock file, not the daemon's. Only the files that define the
  requested modules are parsed, found by a text search for `defmodule`
  over `<root>/*/lib/**/*.ex`; whatever those modules `use`, import or
  hook with `@before_compile` is looked up in turn, until nothing new is
  found.

  The parsed files go through the same walker as project files, so a
  dependency's `__using__` and `__before_compile__` quote bodies, imports
  and definitions are read exactly as a project module's are. Dependency
  code is never loaded or run. A module whose source is not found, or
  does not parse, is simply absent: a `use` or `import` of it stays a gap.

  The public macros of each loaded module (`macros`) are kept apart: a
  macro may take its arguments as syntax rather than code, so the calls
  inside them cannot be checked from source.
  """

  @defmodule ~r/^\s*defmodule\s+([A-Z][\w.]*)/m

  @type loaded :: %{
          facts: %{String.t() => map()},
          definitions: %{String.t() => map()},
          macros: %{String.t() => MapSet.t({atom(), non_neg_integer()})}
        }

  @doc """
  The project's dependency folder: the one the xref compile fetches into
  (`Giulia.Context.Indexer.giulia_deps_path/1`), else the project's own
  `deps/`; `nil` when neither exists.
  """
  @spec root(String.t()) :: String.t() | nil
  def root(project_path) do
    Enum.find(
      [Giulia.Context.Indexer.giulia_deps_path(project_path), Path.join(project_path, "deps")],
      &File.dir?/1
    )
  end

  @doc """
  Load `names` and everything they bring in from the dependency source
  under `root`. `analyze` parses one `{path, source}` into the walker's
  per-file result (`facts`, `definitions`, `macros`), or an error.
  """
  @spec load([String.t()], String.t() | nil, ({String.t(), String.t()} -> term())) :: loaded()
  def load(_names, nil, _analyze), do: empty()
  def load([], _root, _analyze), do: empty()

  def load(names, root, analyze) do
    index = module_index(root)
    load_names(Enum.uniq(names), index, analyze, MapSet.new(), MapSet.new(), empty())
  end

  defp load_names([], _index, _analyze, _requested, _parsed, acc), do: acc

  defp load_names(names, index, analyze, requested, parsed, acc) do
    requested = Enum.reduce(names, requested, &MapSet.put(&2, &1))

    files =
      names
      |> Enum.flat_map(&Map.get(index, &1, []))
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(parsed, &1))

    {acc, new_facts} =
      Enum.reduce(files, {acc, %{}}, fn path, {acc, new_facts} ->
        case read_and_analyze(path, analyze) do
          {:ok, file} ->
            {%{
               facts: Map.merge(acc.facts, file.facts),
               definitions: Map.merge(acc.definitions, file.definitions),
               macros: Map.merge(acc.macros, file.macros, fn _m, a, b -> MapSet.union(a, b) end)
             }, Map.merge(new_facts, file.facts)}

          :error ->
            {acc, new_facts}
        end
      end)

    next =
      new_facts
      |> Enum.flat_map(fn {_module, f} -> referenced(f) end)
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(requested, &1))

    load_names(next, index, analyze, requested, Enum.into(files, parsed), acc)
  end

  defp read_and_analyze(path, analyze) do
    with {:ok, source} <- File.read(path),
         {:ok, file} <- analyze.({path, source}) do
      {:ok, file}
    else
      _ -> :error
    end
  end

  # Modules a dependency module brings in: what it uses or hooks, and what
  # its __using__ / __before_compile__ bodies use or import.
  defp referenced(facts) do
    contributions = facts.using ++ facts.template_using ++ facts.before_compile_defs

    directives =
      for c <- contributions,
          %{type: type, module: module} <- c.directives,
          type in [:use, :import],
          do: module

    hooks = for c <- contributions, hook <- c.before_compile, do: hook

    facts.uses ++ facts.before_compile ++ directives ++ hooks
  end

  # name => [files whose text defines it]; the parse confirms the name.
  defp module_index(root) do
    root
    |> Path.join("*/lib/**/*.ex")
    |> Path.wildcard()
    |> Enum.reduce(%{}, fn path, index ->
      case File.read(path) do
        {:ok, text} ->
          @defmodule
          |> Regex.scan(text, capture: :all_but_first)
          |> Enum.reduce(index, fn [name], acc -> Map.update(acc, name, [path], &[path | &1]) end)

        {:error, _} ->
          index
      end
    end)
  end

  defp empty, do: %{facts: %{}, definitions: %{}, macros: %{}}
end
