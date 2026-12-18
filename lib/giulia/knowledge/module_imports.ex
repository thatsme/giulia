defmodule Giulia.Knowledge.ModuleImports do
  @moduledoc """
  The modules each project module imports, for dead-code detection: a local
  call `name(...)` in a module may reach `name` in any module it imports.

  Two sources:

    * **Explicit** — the `import` directives of the module's file, with
      their `only:` list when it is a literal list of `name/arity`.
    * **Through `use`** — for each project module the file `use`s, every
      `import` written inside a `quote` in that module's source. This is how
      `use MyAppWeb, :html` brings `import MyAppWeb.CoreComponents` and a
      shared router helper module brings its imports. Which `quote` a given
      `use` expands is not decided (it may depend on the `use` option), so
      every quoted import of the used module counts: a function can be
      counted as reached through an import its caller never gets, never the
      other way round.

  Imports are per file: a file with several modules gives each of them
  the file's imports.
  """

  @type import_entry :: %{module: String.t(), only: [String.t()] | nil}

  @doc """
  `%{module => [import_entry]}` for every module defined in `all_asts`
  (`%{file_path => ast_data}`), modules without imports left out.
  """
  @spec by_module(%{String.t() => map()}) :: %{String.t() => [import_entry()]}
  def by_module(all_asts) do
    files_by_module =
      for {path, data} <- all_asts, %{name: name} <- data[:modules] || [], into: %{} do
        {name, path}
      end

    quoted = quoted_imports_of_used(all_asts, files_by_module)

    Enum.reduce(all_asts, %{}, fn {_path, data}, acc ->
      case file_imports(data[:imports] || [], quoted) do
        [] -> acc
        imports -> Enum.reduce(data[:modules] || [], acc, &Map.put(&2, &1.name, imports))
      end
    end)
  end

  @doc """
  `called` (as collected by `Giulia.Knowledge.Metrics.collect_all_calls/1`)
  with, for every local call `{module, :local, name, arity}`, a call
  `{imported, name, arity}` to each module `module` imports that may
  provide `name/arity`.
  """
  @spec expand_local_calls(MapSet.t(), %{String.t() => [import_entry()]}) :: MapSet.t()
  def expand_local_calls(called, imports_by_module) when map_size(imports_by_module) == 0,
    do: called

  def expand_local_calls(called, imports_by_module) do
    Enum.reduce(called, called, fn
      {module, :local, name, arity}, acc ->
        imports_by_module
        |> Map.get(module, [])
        |> Enum.filter(&provides?(&1, name, arity))
        |> Enum.reduce(acc, &MapSet.put(&2, {&1.module, name, arity}))

      _call, acc ->
        acc
    end)
  end

  @doc """
  The modules among `imports` that may provide a function named `name`, at
  any arity (template references carry no arity).
  """
  @spec providers([import_entry()], String.t()) :: [String.t()]
  def providers(imports, name) do
    for %{module: module, only: only} <- imports,
        only == nil or Enum.any?(only, &String.starts_with?(&1, name <> "/")),
        do: module
  end

  defp provides?(%{only: nil}, _name, _arity), do: true
  defp provides?(%{only: only}, name, arity), do: "#{name}/#{arity}" in only

  defp file_imports(directives, quoted) do
    explicit =
      for %{type: :import, module: module} = directive <- directives,
          do: %{module: module, only: only(directive)}

    through_use =
      for %{type: :use, module: module} <- directives,
          imported <- Map.get(quoted, module, []),
          do: %{module: imported, only: nil}

    Enum.uniq(explicit ++ through_use)
  end

  # `except:` is not applied: the result can only count more as reached.
  defp only(%{only: only}) when is_list(only), do: only
  defp only(_directive), do: nil

  # used module => modules imported inside its quotes, read only for
  # project modules some file `use`s.
  defp quoted_imports_of_used(all_asts, files_by_module) do
    used =
      for {_path, data} <- all_asts,
          %{type: :use, module: module} <- data[:imports] || [],
          Map.has_key?(files_by_module, module),
          uniq: true,
          do: module

    Map.new(used, fn module ->
      {module, quoted_imports(Map.fetch!(files_by_module, module), module)}
    end)
  end

  defp quoted_imports(path, module) do
    with {:ok, source} <- File.read(path),
         {:ok, ast} <- Code.string_to_quoted(source) do
      {_ast, imports} =
        Macro.prewalk(ast, [], fn
          {:quote, _, _} = node, acc -> {node, imports_in_quote(node, module) ++ acc}
          node, acc -> {node, acc}
        end)

      Enum.uniq(imports)
    else
      _ -> []
    end
  end

  defp imports_in_quote(quote_node, module) do
    {_ast, imports} =
      Macro.prewalk(quote_node, [], fn
        {:import, _, [{:__aliases__, _, parts} | _]} = node, acc ->
          {node, [module_name(parts, module) | acc]}

        node, acc ->
          {node, acc}
      end)

    imports
  end

  defp module_name([{:__MODULE__, _, _} | rest], module),
    do: Enum.join([module | Enum.map(rest, &Atom.to_string/1)], ".")

  defp module_name(parts, _module), do: Enum.map_join(parts, ".", &part/1)

  defp part(atom) when is_atom(atom), do: Atom.to_string(atom)
  defp part(other), do: Macro.to_string(other)
end
