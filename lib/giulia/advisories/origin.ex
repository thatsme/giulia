defmodule Giulia.Advisories.Origin do
  @moduledoc """
  Which dependency of a project brings a locked package in.

  The declared dependencies come from `mix.exs` (`Giulia.Advisories.MixFile`),
  those between packages from the lock file. The lock file has none for a
  package from Git: they are read from the `mix.exs` of its fetched source.

  A dependency that a package marks as `optional: true`, or has only for other
  environments than `:prod`, is not brought in by that package.

  Nothing is guessed: when a list of dependencies could not be read, a package
  that no path reaches is `"unknown"`, and not one that `mix.exs` does not reach.
  """

  alias Giulia.Advisories.{Lock, MixFile}

  @typedoc """
  `declared` are the project's own dependencies with their `only`, `users` the
  packages that bring each package in. `unread` names the packages and files
  whose dependencies are not known in full; `own_unread?` is true when the
  project's own are among them.
  """
  @type t :: %{
          declared: %{String.t() => [String.t()] | nil | :unknown},
          users: %{String.t() => [String.t()]},
          unread: [String.t()],
          own_unread?: boolean()
        }
  @type path :: %{path: [String.t()], only: [String.t()] | nil | :unknown}
  @type origin :: %{
          status: String.t(),
          direct: boolean() | :unknown,
          only: [String.t()] | nil | :unknown,
          paths: [path()],
          unread: [String.t()]
        }

  @doc """
  Prepare the answers for one lock file: its `entries`, what the `mix.exs` files
  beside it declare, and the `folders` that may hold fetched sources, the best
  first.
  """
  @spec new([Lock.entry()], MixFile.t(), [String.t()]) :: t()
  def new(entries, mix, folders) do
    {own, of_paths} = Enum.split_with(mix.dependencies, &is_nil(&1.from))

    {edges, unread} =
      Enum.unzip(
        Enum.map(entries, &brought(&1, folders)) ++ Enum.map(of_paths, &brings(&1.from, &1))
      )

    %{
      declared: declared(own),
      users: edges |> Enum.concat() |> Enum.group_by(&elem(&1, 1), &elem(&1, 0)),
      unread: [not_read(mix) | unread] |> Enum.concat() |> Enum.uniq() |> Enum.sort(),
      own_unread?: Enum.any?(mix.unread, &is_nil(&1.from))
    }
  end

  defp not_read(mix) do
    elsewhere =
      for %{path: path, followed: false, app: app} when path != nil <- mix.dependencies, do: app

    Enum.map(mix.unread, & &1.file) ++ elsewhere
  end

  @doc "How `app` gets into the project."
  @spec of(t(), String.t()) :: origin()
  def of(origins, app) do
    direct = is_map_key(origins.declared, app) or (origins.own_unread? and :unknown)
    paths = paths(origins, app)

    %{
      status: status(direct, paths, origins.unread),
      direct: direct,
      only: origins.declared[app],
      paths: paths,
      unread: origins.unread
    }
  end

  defp status(direct, paths, _unread) when direct == true or paths != [], do: "found"
  defp status(_direct, [], []), do: "not_reached_from_mix_exs"
  defp status(_direct, [], _unread), do: "unknown"

  # An umbrella declares a package once per application that uses it.
  defp declared(own) do
    Enum.reduce(own, %{}, fn %{app: app, only: only}, declared ->
      Map.update(declared, app, only, &either(&1, only))
    end)
  end

  defp either(left, right) when is_list(left) and is_list(right), do: Enum.uniq(left ++ right)
  defp either(left, right) when left == nil or right == nil, do: nil
  defp either(_, _), do: :unknown

  # ---------------------------------------------------------------------------
  # What a package brings in: {user, package} pairs and what is not known
  # ---------------------------------------------------------------------------

  defp brought(%{source: :hex, dependencies: dependencies, app: app}, _folders)
       when is_list(dependencies),
       do: {for(%{optional: false} = dependency <- dependencies, do: {app, dependency.app}), []}

  defp brought(%{source: :git, app: app}, folders) do
    folder =
      Enum.find_value(folders, fn folder ->
        source = Path.join(folder, app)
        if File.regular?(Path.join(source, "mix.exs")), do: source
      end)

    if folder do
      %{dependencies: dependencies, unread: unread} = MixFile.declared(folder)
      {edges, unknown} = dependencies |> Enum.map(&brings(app, &1)) |> Enum.unzip()
      by_path = for %{path: path, app: app} when path != nil <- dependencies, do: app
      {Enum.concat(edges), Enum.concat([by_path, Enum.map(unread, fn _ -> app end) | unknown])}
    else
      {[], [app]}
    end
  end

  defp brought(%{app: app}, _folders), do: {[], [app]}

  defp brings(_user, %{optional: true}), do: {[], []}
  defp brings(user, %{only: :unknown}), do: {[], [user]}

  defp brings(user, %{only: only, app: app}),
    do: {if(only == nil or "prod" in only, do: [{user, app}], else: []), []}

  # ---------------------------------------------------------------------------
  # Paths
  # ---------------------------------------------------------------------------

  # From `app` back to its users, breadth first: `next` holds for each package
  # the following one on a shortest path to `app`.
  defp paths(origins, app) do
    next = backwards([app], origins.users, %{app => nil})

    for {direct, only} <- Enum.sort(origins.declared),
        direct != app,
        is_map_key(next, direct),
        do: %{path: follow(direct, next), only: only}
  end

  defp backwards([], _users, next), do: next

  defp backwards(level, users, next) do
    {level, next} =
      for package <- level, user <- Enum.sort(Map.get(users, package, [])), reduce: {[], next} do
        {level, next} when is_map_key(next, user) -> {level, next}
        {level, next} -> {[user | level], Map.put(next, user, package)}
      end

    backwards(Enum.reverse(level), users, next)
  end

  defp follow(nil, _next), do: []
  defp follow(package, next), do: [package | follow(next[package], next)]
end
