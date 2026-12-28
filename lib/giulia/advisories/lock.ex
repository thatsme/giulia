defmodule Giulia.Advisories.Lock do
  @moduledoc """
  The locked dependencies of a project, read from `mix.lock`.

  The file is parsed and only literals are accepted. It is never evaluated: a
  lock file of somebody else's repository could hold any code. Names stay
  strings, so it cannot create atoms either.

  An entry has two names that can differ (the `hex:` option of a dependency):
  `app`, its key in the lock file, is the OTP application; `package` is the
  package in the Hex repository, which advisories name.

  Path dependencies are not in a lock file.
  """

  @max_bytes 5_000_000
  @public "hexpm"

  @type dependency :: %{app: String.t(), package: String.t(), optional: boolean()}
  @type entry :: %{
          source: :hex | :git | :other,
          app: String.t(),
          package: String.t() | nil,
          version: String.t() | nil,
          repository: String.t() | nil,
          dependencies: [dependency()] | :unknown,
          lock: String.t()
        }
  @type skip_reason :: :private_organisation | :other_repository | :git | :other_source

  @doc """
  The entries of the project's `mix.lock` and of the lock files of its
  umbrella applications (`apps/*/mix.lock`), sorted by application.
  """
  @spec read(String.t()) :: {:ok, [entry()]} | {:error, :no_lock | {:unreadable_lock, String.t()}}
  def read(project_path) do
    case lock_files(project_path) do
      [] -> {:error, :no_lock}
      files -> read_all(files, project_path)
    end
  end

  @doc "Why advisories cannot be matched to `entry`, or `nil` when they can."
  @spec skip_reason(entry()) :: skip_reason() | nil
  def skip_reason(%{source: :hex, repository: @public}), do: nil
  def skip_reason(%{source: :hex, repository: @public <> ":" <> _}), do: :private_organisation
  def skip_reason(%{source: :hex}), do: :other_repository
  def skip_reason(%{source: :git}), do: :git
  def skip_reason(%{source: :other}), do: :other_source

  defp lock_files(project_path) do
    Enum.filter(
      [
        Path.join(project_path, "mix.lock")
        | Path.wildcard(Path.join(project_path, "apps/*/mix.lock"))
      ],
      &File.regular?/1
    )
  end

  defp read_all(files, project_path) do
    files
    |> Enum.reduce_while([], fn file, entries ->
      name = Path.relative_to(file, project_path)

      case read_file(file, name) do
        {:ok, more} -> {:cont, more ++ entries}
        {:error, message} -> {:halt, {:error, {:unreadable_lock, "#{name}: #{message}"}}}
      end
    end)
    |> case do
      {:error, _} = error -> error
      entries -> {:ok, Enum.sort_by(entries, &{&1.app, &1.lock})}
    end
  end

  defp read_file(file, name) do
    with {:ok, text} <- read_text(file),
         {:ok, quoted} <- parse(text),
         {:ok, lock} when is_map(lock) <- literal(quoted) do
      entries(lock, name)
    else
      {:ok, _not_a_map} -> {:error, "not a map"}
      :error -> {:error, "holds something other than literal values"}
      {:error, _} = error -> error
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

  # Atoms are returned as strings, so none is created from the file.
  defp parse(text) do
    options = [emit_warnings: false, static_atoms_encoder: fn name, _meta -> {:ok, name} end]

    case Code.string_to_quoted(text, options) do
      {:ok, quoted} -> {:ok, quoted}
      {:error, {meta, _message, _token}} -> {:error, "syntax error on line #{meta[:line]}"}
    end
  end

  defp literal({:%{}, _meta, pairs}) when is_list(pairs) do
    with {:ok, pairs} <- literals(pairs),
         true <- Enum.all?(pairs, &match?({_, _}, &1)) do
      {:ok, Map.new(pairs)}
    else
      _ -> :error
    end
  end

  defp literal({:{}, _meta, values}) when is_list(values),
    do: with({:ok, values} <- literals(values), do: {:ok, List.to_tuple(values)})

  defp literal({left, right}),
    do: with({:ok, values} <- literals([left, right]), do: {:ok, List.to_tuple(values)})

  defp literal(values) when is_list(values), do: literals(values)

  defp literal(value) when is_binary(value) or is_number(value) or value in [true, false, nil],
    do: {:ok, value}

  defp literal(_code), do: :error

  defp literals(values) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, done} ->
      case literal(value) do
        {:ok, value} -> {:cont, {:ok, [value | done]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      :error -> :error
    end
  end

  defp entries(lock, name) do
    Enum.reduce_while(lock, {:ok, []}, fn {app, value}, {:ok, entries} ->
      case is_binary(app) and is_tuple(value) and entry(Tuple.to_list(value)) do
        %{} = entry -> {:cont, {:ok, [Map.merge(entry, %{app: app, lock: name}) | entries]}}
        _ -> {:halt, {:error, "unexpected entry #{inspect(app)}"}}
      end
    end)
  end

  # {:hex, package, version, checksum, managers, dependencies, repository,
  # checksum}. Older versions of Hex wrote fewer elements; like Hex itself, an
  # entry without a repository is taken as one of the public repository.
  defp entry(["hex", package, version | rest]) when is_binary(package) and is_binary(version) do
    repository = Enum.at(rest, 3) || @public

    with true <- is_binary(repository),
         {:ok, dependencies} <- dependencies(Enum.at(rest, 2)) do
      %{
        source: :hex,
        package: package,
        version: version,
        repository: repository,
        dependencies: dependencies
      }
    else
      _ -> :error
    end
  end

  defp entry(["hex" | _]), do: :error
  defp entry(["git" | _]), do: without_package(:git)
  defp entry(_), do: without_package(:other)

  defp without_package(source),
    do: %{source: source, package: nil, version: nil, repository: nil, dependencies: :unknown}

  defp dependencies(nil), do: {:ok, :unknown}

  defp dependencies(list) when is_list(list) do
    dependencies = Enum.map(list, &dependency/1)
    if :error in dependencies, do: :error, else: {:ok, dependencies}
  end

  defp dependencies(_), do: :error

  defp dependency({app, _requirement, options}) when is_binary(app) and is_list(options) do
    options = for {key, value} <- options, into: %{}, do: {key, value}
    %{app: app, package: options["hex"] || app, optional: options["optional"] == true}
  end

  defp dependency(_), do: :error
end
