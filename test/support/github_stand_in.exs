defmodule Giulia.Test.GitHubStandIn do
  @moduledoc """
  Local repositories that stand in for GitHub, and a projects root to clone
  them into. `Giulia.Projects.Sources` reaches them through its remote base
  address, so no test needs the network.
  """

  alias Giulia.Projects.Sources

  @doc "An empty projects root and an empty set of repositories."
  @spec new() :: map()
  def new do
    dir = Path.join(System.tmp_dir!(), "giulia_github_#{System.unique_integer([:positive])}")
    root = Path.join(dir, "projects")
    File.mkdir_p!(root)

    %{
      dir: dir,
      root: root,
      file: Path.join(dir, "data/project_sources.json"),
      credentials: Path.join(dir, "data/git_credentials.json")
    }
  end

  @doc """
  Delete the folders. A Git command whose task was stopped can write for a
  moment longer, so the deletion is repeated until it succeeds.
  """
  @spec delete(map()) :: term()
  def delete(hub), do: wait_until(fn -> match?({:ok, _}, File.rm_rf(hub.dir)) end)

  @doc "Options for `Sources.start_link/1`."
  @spec options(map(), keyword()) :: keyword()
  def options(hub, extra \\ []) do
    Keyword.merge(
      [
        root: hub.root,
        file: hub.file,
        credentials: hub.credentials,
        remote_base: "file://#{hub.dir}/remote/",
        busy_ms: 100
      ],
      extra
    )
  end

  @doc "Turn managed projects on until the end of the test."
  @spec enable() :: :ok
  def enable, do: set_env("GIULIA_MANAGED_PROJECTS", "true")

  @doc "Set an environment variable until the end of the test."
  @spec set_env(String.t(), String.t()) :: :ok
  def set_env(name, value) do
    previous = System.get_env(name)
    System.put_env(name, value)

    ExUnit.Callbacks.on_exit(fn ->
      if previous, do: System.put_env(name, previous), else: System.delete_env(name)
    end)
  end

  @doc "Commit `files` to acme/`name`, which is created on its first commit."
  @spec commit(map(), String.t(), %{String.t() => String.t()}, keyword()) :: String.t()
  def commit(hub, name, files, opts \\ []) do
    path = remote(hub, name)

    unless File.dir?(path) do
      File.mkdir_p!(path)
      git!(path, ["init", "-q", "-b", "main"])
    end

    for {file, text} <- files do
      File.mkdir_p!(Path.dirname(Path.join(path, file)))
      File.write!(Path.join(path, file), text)
    end

    git!(path, ["add", "-A"])
    git!(path, ["commit", "-q", "--allow-empty", "-m", "x"] ++ Keyword.get(opts, :args, []))
    git!(path, ["rev-parse", "HEAD"])
  end

  @doc "The folder of the repository acme/`name`."
  @spec remote(map(), String.t()) :: String.t()
  def remote(hub, name), do: Path.join(hub.dir, "remote/acme/#{name}.git")

  @doc "Run Git in `path` and return its output."
  @spec git!(String.t(), [String.t()]) :: String.t()
  def git!(path, args) do
    author = ["-c", "user.name=t", "-c", "user.email=t@example.org"]
    {output, 0} = System.cmd("git", ["-C", path] ++ author ++ args, stderr_to_stdout: true)
    String.trim(output)
  end

  @doc "The listed source `name`."
  @spec source(String.t()) :: map() | nil
  def source(name) do
    {:ok, sources} = Sources.list()
    Enum.find(sources, &(&1.name == name))
  end

  @doc "Wait until `fun` returns a true value, and return it."
  @spec wait_until((-> term()), non_neg_integer()) :: term()
  def wait_until(fun, attempts \\ 300) do
    cond do
      result = fun.() -> result
      attempts == 0 -> raise "condition not met in time"
      true -> Process.sleep(50) && wait_until(fun, attempts - 1)
    end
  end
end
