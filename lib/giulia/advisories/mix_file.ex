defmodule Giulia.Advisories.MixFile do
  @moduledoc """
  The dependencies that `mix.exs` files declare.

  A lock file says neither which packages the project asks for itself nor which
  dependencies come from a path. The files are parsed, never evaluated, and
  names stay strings. The `deps:` of `project/0` is followed through functions
  without arguments and `++`. What is computed in any other way is left out, and
  the file is reported as unread.

  `read/1` reads the project's own `mix.exs`, those of its umbrella
  applications and those of path dependencies inside the project folder.
  Umbrella applications are the project's own code and are not dependencies
  here.
  """

  @max_bytes 1_000_000

  @typedoc """
  `only` holds the environments of the `only:` option, `nil` for all. `from` is
  the path dependency whose `mix.exs` declares it, `nil` for the project itself.
  `followed` is true for a path dependency in the project folder.
  """
  @type dependency :: %{
          app: String.t(),
          path: String.t() | nil,
          followed: boolean(),
          only: [String.t()] | nil | :unknown,
          optional: boolean(),
          file: String.t(),
          from: String.t() | nil
        }
  @typedoc "`from` as in `t:dependency/0`."
  @type unread :: %{file: String.t(), reason: String.t(), from: String.t() | nil}
  @type t :: %{dependencies: [dependency()], unread: [unread()], files: [String.t()]}

  @doc """
  The dependencies declared from `project_path`, and the files not read in full.

  `files` are all that were looked at, relative to `project_path`.
  """
  @spec read(String.t()) :: t()
  def read(project_path) do
    root = Path.expand(project_path)
    file = Path.join(root, "mix.exs")

    case read_file(file) do
      {:ok, project} ->
        apps = umbrella_apps(root, project.apps_path)
        files = [file | Enum.map(apps, &Path.join(&1, "mix.exs"))]
        # Every file read or waiting to be, with the path dependency it is of.
        known = Map.new(files, &{&1, nil})
        walk(files, known, root, MapSet.new(apps), %{dependencies: [], unread: [], files: []})

      {:error, reason} ->
        unread = [%{file: "mix.exs", reason: reason, from: nil}]
        %{dependencies: [], unread: unread, files: ["mix.exs"]}
    end
  end

  @doc "What the one `mix.exs` in `folder` declares; nothing is followed."
  @spec declared(String.t()) :: t()
  def declared(folder) do
    file = Path.join(folder, "mix.exs")

    case read_file(file) do
      {:ok, project} ->
        origin = %{file: "mix.exs", from: nil}
        described = Enum.map(project.dependencies, &Map.merge(&1, origin))
        %{dependencies: described, unread: problem(project, origin), files: ["mix.exs"]}

      {:error, reason} ->
        unread = [%{file: "mix.exs", reason: reason, from: nil}]
        %{dependencies: [], unread: unread, files: ["mix.exs"]}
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

  defp walk([], _known, _root, _apps, found) do
    %{
      dependencies: Enum.sort_by(found.dependencies, &{&1.app, &1.file}),
      unread: Enum.sort_by(found.unread, & &1.file),
      files: Enum.sort(found.files)
    }
  end

  defp walk([file | files], known, root, apps, found) do
    origin = %{file: Path.relative_to(file, root), from: known[file]}
    {project, unread} = read_or_empty(file, origin)
    declared = in_folder(project.dependencies, file, root, apps)
    next = declared |> to_follow(file) |> Map.drop(Map.keys(known))

    walk(files ++ Map.keys(next), Map.merge(known, next), root, apps, %{
      dependencies: Enum.map(declared, &Map.merge(&1, origin)) ++ found.dependencies,
      unread: unread ++ found.unread,
      files: [origin.file | found.files]
    })
  end

  defp read_or_empty(file, origin) do
    case read_file(file) do
      {:ok, project} -> {project, problem(project, origin)}
      {:error, reason} -> {%{dependencies: []}, [Map.put(origin, :reason, reason)]}
    end
  end

  defp in_folder(dependencies, file, root, apps) do
    dependencies
    |> outside(file, apps)
    |> Enum.map(&%{&1 | followed: inside?(&1, file, root)})
  end

  # An umbrella application is not a dependency, by path or otherwise.
  defp outside(dependencies, file, apps),
    do: Enum.reject(dependencies, &(&1.path && target(&1.path, file) in apps))

  defp inside?(%{path: nil}, _file, _root), do: false

  defp inside?(%{path: path}, file, root),
    do: String.starts_with?(target(path, file), root <> "/")

  defp to_follow(declared, file) do
    for %{followed: true} = dependency <- declared,
        into: %{},
        do: {Path.join(target(dependency.path, file), "mix.exs"), dependency.app}
  end

  defp target(path, file), do: Path.expand(path, Path.dirname(file))

  defp problem(%{problem: nil}, _origin), do: []
  defp problem(%{problem: reason}, origin), do: [Map.put(origin, :reason, reason)]

  # ---------------------------------------------------------------------------
  # One file
  # ---------------------------------------------------------------------------

  # `problem` says why `dependencies` may lack some.
  defp read_file(file) do
    with {:ok, text} <- read_text(file),
         {:ok, quoted} <- parse(text),
         functions = functions(quoted),
         {:ok, project} <- project(functions),
         {:ok, apps_path} <- apps_path(project) do
      {_, listed} = List.keyfind(project, "deps", 0, {"deps", []})
      {values, complete?} = list(listed, functions, [])
      dependencies = Enum.map(values, &dependency/1)

      {:ok,
       %{
         apps_path: apps_path,
         dependencies: for({%{} = dependency, _} <- dependencies, do: dependency),
         problem: problem_in(dependencies, complete?)
       }}
    end
  end

  defp problem_in(_dependencies, false), do: "the dependency list is computed"

  defp problem_in(dependencies, true) do
    if Enum.any?(dependencies, &match?({_, false}, &1)),
      do: "a dependency in the list is computed"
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

  # The values found, and whether they are all of them.
  defp list(values, _functions, _seen) when is_list(values), do: {values, true}

  defp list({:++, _, [left, right]}, functions, seen) do
    {left, left_complete?} = list(left, functions, seen)
    {right, right_complete?} = list(right, functions, seen)
    {left ++ right, left_complete? and right_complete?}
  end

  defp list({name, _, arguments}, functions, seen)
       when is_binary(name) and arguments in [nil, []] do
    if name in seen or not is_map_key(functions, name),
      do: {[], false},
      else: list(functions[name], functions, [name | seen])
  end

  defp list(_, _functions, _seen), do: {[], false}

  # ---------------------------------------------------------------------------
  # One dependency: what is known of it, and whether that is everything
  # ---------------------------------------------------------------------------

  defp dependency({:{}, _, [app, _requirement, options]}) when is_binary(app),
    do: dependency(app, options)

  defp dependency({app, requirement}) when is_binary(app) and is_binary(requirement),
    do: dependency(app, [])

  defp dependency({app, options}) when is_binary(app), do: dependency(app, options)
  defp dependency(_), do: {nil, false}

  defp dependency(app, options) do
    if is_list(options) and Enum.all?(options, &match?({_, _}, &1)) do
      options = Map.new(options)
      {path, path?} = path(options["path"])
      {optional, optional?} = optional(options["optional"])
      only = only(options["only"])
      described = %{app: app, path: path, followed: false, only: only, optional: optional}
      {described, path? and optional?}
    else
      {%{app: app, path: nil, followed: false, only: :unknown, optional: false}, false}
    end
  end

  defp path(path) when is_binary(path) or is_nil(path), do: {path, true}
  defp path(_), do: {nil, false}

  defp optional(value) when value in [nil, false], do: {false, true}
  defp optional(true), do: {true, true}
  defp optional(_), do: {false, false}

  defp only(nil), do: nil
  defp only(environment) when is_binary(environment), do: [environment]

  defp only(environments) do
    if is_list(environments) and Enum.all?(environments, &is_binary/1),
      do: environments,
      else: :unknown
  end
end
