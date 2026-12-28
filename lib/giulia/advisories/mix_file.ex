defmodule Giulia.Advisories.MixFile do
  @moduledoc """
  The path dependencies of a project, read from its `mix.exs` files.

  A lock file does not list them. The files are parsed, never evaluated, and
  names stay strings. The `deps:` of `project/0` is followed through functions
  without arguments and `++`; a list computed in any other way is reported as
  unread, with the file.

  Read are the project's own `mix.exs`, those of its umbrella applications and
  those of path dependencies inside the project folder. Umbrella applications
  are the project's own code and are not dependencies here.
  """

  @max_bytes 1_000_000

  @type path_dependency :: %{app: String.t(), path: String.t(), file: String.t()}
  @type unread :: %{file: String.t(), reason: String.t()}
  @type dependencies :: %{paths: [path_dependency()], unread: [unread()]}

  @doc "The path dependencies found from `project_path`, and the files that could not be read."
  @spec path_dependencies(String.t()) :: dependencies()
  def path_dependencies(project_path) do
    root = Path.expand(project_path)
    file = Path.join(root, "mix.exs")

    case read(file) do
      {:ok, project} ->
        apps = umbrella_apps(root, project.apps_path)
        files = [file | Enum.map(apps, &Path.join(&1, "mix.exs"))]
        known = files |> Map.new(&{&1, nil}) |> Map.put(file, {:ok, project})
        walk(files, known, root, MapSet.new(apps), %{paths: [], unread: []})

      {:error, reason} ->
        %{paths: [], unread: [%{file: "mix.exs", reason: reason}]}
    end
  end

  defp umbrella_apps(_root, nil), do: []

  defp umbrella_apps(root, apps_path) do
    root
    |> Path.join(apps_path)
    |> Path.join("*/mix.exs")
    |> Path.wildcard()
    |> Enum.map(&Path.dirname/1)
  end

  # `known` holds the files read or waiting to be, so a cycle ends.
  defp walk([], _known, _root, _apps, found) do
    %{paths: Enum.sort_by(found.paths, &{&1.app, &1.file}), unread: Enum.sort(found.unread)}
  end

  defp walk([file | files], known, root, apps, found) do
    name = Path.relative_to(file, root)

    case known[file] || read(file) do
      {:ok, project} ->
        paths = outside(project.paths, file, apps)
        next = Enum.reject(inside(paths, file, root), &is_map_key(known, &1))
        known = Map.merge(Map.new(next, &{&1, nil}), known)
        paths = Enum.map(paths, &Map.put(&1, :file, name))
        walk(files ++ next, known, root, apps, %{found | paths: paths ++ found.paths})

      {:error, reason} ->
        unread = [%{file: name, reason: reason} | found.unread]
        walk(files, known, root, apps, %{found | unread: unread})
    end
  end

  # An umbrella application is not a dependency, by path or otherwise.
  defp outside(paths, file, apps) do
    for {app, path} <- paths, target(path, file) not in apps, do: %{app: app, path: path}
  end

  # The mix.exs files of the dependencies in the project folder.
  defp inside(paths, file, root) do
    for %{path: path} <- paths,
        target = target(path, file),
        String.starts_with?(target, root <> "/"),
        uniq: true,
        do: Path.join(target, "mix.exs")
  end

  defp target(path, file), do: Path.expand(path, Path.dirname(file))

  # ---------------------------------------------------------------------------
  # One file
  # ---------------------------------------------------------------------------

  defp read(file) do
    with {:ok, text} <- read_text(file),
         {:ok, quoted} <- parse(text),
         functions = functions(quoted),
         {:ok, project} <- project(functions),
         {:ok, apps_path} <- apps_path(project),
         {:ok, dependencies} <- list(List.keyfind(project, "deps", 0, {"deps", []}), functions),
         {:ok, paths} <- paths(dependencies) do
      {:ok, %{apps_path: apps_path, paths: paths}}
    end
  end

  defp read_text(file) do
    with {:ok, %{size: size}} when size <= @max_bytes <- File.stat(file),
         {:ok, text} <- File.read(file) do
      {:ok, text}
    else
      {:ok, _too_large} -> {:error, "larger than #{@max_bytes} bytes"}
      {:error, reason} -> {:error, to_string(:file.format_error(reason))}
    end
  end

  defp parse(text) do
    options = [emit_warnings: false, static_atoms_encoder: fn name, _meta -> {:ok, name} end]

    with {:error, {meta, _message, _token}} <- Code.string_to_quoted(text, options),
         do: {:error, "syntax error on line #{meta[:line]}"}
  end

  # Bodies of the functions without arguments, by name. A name defined more
  # than once has no single body.
  defp functions(quoted) do
    {_, found} =
      Macro.prewalk(quoted, [], fn
        {kind, _, [{name, _, arguments}, [{key, body}]]} = node, found
        when kind in ["def", "defp"] and arguments in [nil, []] and key in [:do, "do"] ->
          {node, [{name, body} | found]}

        node, found ->
          {node, found}
      end)

    found
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn
      {name, [body]} -> {name, last(body)}
      {name, _several} -> {name, :several}
    end)
  end

  defp last({:__block__, _, [_ | _] = expressions}), do: List.last(expressions)
  defp last(body), do: body

  defp project(%{"project" => project}) when is_list(project) do
    if Enum.all?(project, &match?({key, _} when is_binary(key), &1)),
      do: {:ok, project},
      else: {:error, "project/0 is not a literal keyword list"}
  end

  defp project(_), do: {:error, "project/0 is not a literal keyword list"}

  defp apps_path(project) do
    case List.keyfind(project, "apps_path", 0) do
      nil -> {:ok, nil}
      {_, path} when is_binary(path) -> {:ok, path}
      _ -> {:error, "apps_path is computed"}
    end
  end

  defp list({"deps", value}, functions), do: list(value, functions, [])

  defp list(values, _functions, _seen) when is_list(values), do: {:ok, values}

  defp list({:++, _, [left, right]}, functions, seen) do
    with {:ok, left} <- list(left, functions, seen),
         {:ok, right} <- list(right, functions, seen),
         do: {:ok, left ++ right}
  end

  defp list({name, _, arguments}, functions, seen)
       when is_binary(name) and arguments in [nil, []] do
    if name in seen or not is_map_key(functions, name),
      do: computed(),
      else: list(functions[name], functions, [name | seen])
  end

  defp list(_, _functions, _seen), do: computed()

  defp computed, do: {:error, "the dependency list is computed"}

  defp paths(dependencies) do
    Enum.reduce_while(dependencies, {:ok, []}, fn dependency, {:ok, paths} ->
      case path(dependency) do
        {:ok, nil} -> {:cont, {:ok, paths}}
        {:ok, path} -> {:cont, {:ok, [path | paths]}}
        :error -> {:halt, {:error, "a dependency in the list is computed"}}
      end
    end)
  end

  defp path({:{}, _, [app, _requirement, options]}) when is_binary(app), do: path(app, options)
  defp path({app, options}) when is_binary(app) and is_list(options), do: path(app, options)
  defp path({app, requirement}) when is_binary(app) and is_binary(requirement), do: {:ok, nil}
  defp path(_), do: :error

  defp path(app, options) when is_list(options) do
    case Enum.all?(options, &match?({_, _}, &1)) and List.keyfind(options, "path", 0) do
      nil -> {:ok, nil}
      {_, path} when is_binary(path) -> {:ok, {app, path}}
      _ -> :error
    end
  end

  defp path(_app, _options), do: :error
end
