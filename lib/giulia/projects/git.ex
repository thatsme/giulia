defmodule Giulia.Projects.Git do
  @moduledoc """
  The Git commands behind project sources: clone a repository, bring a clone
  to the newest commit of its branch.

  Git runs as an external command with an argument list, never through a
  shell, asks nothing (`GIT_TERMINAL_PROMPT=0`), uses only the protocol of the
  remote base address (HTTPS), leaves submodules out and is stopped after a
  time limit. Only the newest commit is fetched.

  A clone made here carries the address it was made from in its own
  configuration (`giulia.source`). A folder without that mark is somebody
  else's and is never updated or deleted.

  ## Tokens

  Only `fetch` and `ls-remote` are given a token, through the environment of that one process;
  `priv/git_askpass.sh` answers Git's question for a password with it, for the
  host of the remote base address only. The token is never in an argument, the
  remote address or the clone's configuration. Git's credential helpers, which
  would store it, and its traces, which would print it, are off, and the output
  is filtered for it.
  """

  alias Giulia.Projects.{Credentials, SourceRules, Token}

  @type config :: %{
          root: String.t(),
          remote_base: String.t(),
          time_limit_s: pos_integer(),
          credentials: String.t()
        }
  @typedoc "`:refused`: no access to the repository, with or without a token."
  @type failure :: {:error, String.t() | {:refused, String.t()}}
  @type outcome :: {:cloned | :updated | :unchanged, commit :: String.t()}

  @mark "giulia.source"
  @default_branch "giulia.defaultbranch"
  @kill_after_s 10
  @max_message 500
  @traces ~w(GIT_TRACE GIT_TRACE_CURL GIT_TRACE_PACKET GIT_TRACE_SETUP GIT_CURL_VERBOSE
             GIT_TRACE2 GIT_TRACE2_EVENT GIT_TRACE2_PERF)

  @doc "True when `branch` can be a branch name."
  @spec valid_branch?(String.t()) :: boolean()
  def valid_branch?(branch) do
    match?({_, 0}, System.cmd("git", ["check-ref-format", "refs/heads/" <> branch]))
  end

  @doc "The folder of the source `name`."
  @spec folder(config(), String.t()) :: String.t()
  def folder(config, name), do: Path.join(config.root, name)

  @doc "The temporary folder the source `name` is cloned into, beside its own."
  @spec temporary_folder(config(), String.t()) :: String.t()
  def temporary_folder(config, name), do: Path.join(config.root, ".giulia-clone-" <> name)

  @doc """
  What is at the folder of `source`: `:absent`, `:own` (a clone made here of
  the same repository) or `:foreign` (anything else, a symbolic link included).
  """
  @spec ownership(config(), SourceRules.source()) :: :absent | :own | :foreign
  def ownership(config, source) do
    path = folder(config, source.name)

    case File.lstat(path) do
      {:error, :enoent} ->
        :absent

      {:ok, %{type: :directory}} ->
        with {:ok, %{type: :directory}} <- File.lstat(Path.join(path, ".git")),
             {:ok, url} <- git(config, path, ["config", "--local", "--get", @mark]),
             true <- SourceRules.same_repository?(url, source.url) do
          :own
        else
          _ -> :foreign
        end

      _ ->
        :foreign
    end
  end

  @doc "The commit checked out in the clone at `path`, or `nil`."
  @spec head(config(), String.t()) :: String.t() | nil
  def head(config, path) do
    case git(config, path, ["rev-parse", "--verify", "--quiet", "HEAD^{commit}"]) do
      {:ok, commit} -> commit
      {:error, _} -> nil
    end
  end

  @doc """
  The name of the remote's default branch when the clone at `path` was last
  updated by it, or `nil`.
  """
  @spec default_branch(config(), String.t()) :: String.t() | nil
  def default_branch(config, path) do
    case git(config, path, ["config", "--local", "--get", @default_branch]) do
      {:ok, name} when name != "" -> name
      _ -> nil
    end
  end

  @doc """
  Clone `source` into its temporary folder and rename that into place, so an
  interrupted clone leaves nothing under the project's name.
  """
  @spec clone(config(), SourceRules.source()) :: {:ok, outcome()} | failure()
  def clone(config, source) do
    temporary = temporary_folder(config, source.name)
    branch = source.branch || "main"

    result =
      with {:ok, _} <- File.rm_rf(temporary),
           :ok <- File.mkdir(temporary),
           {:ok, _} <- git(config, temporary, ["init", "-q", "--template=", "-b", branch]),
           {:ok, _} <- git(config, temporary, ["config", @mark, source.url]),
           {:ok, _} <- git(config, temporary, ["remote", "add", "--", "origin", source.url]),
           {:ok, commit} <- fetch(config, temporary, source),
           :ok <- reset(config, temporary, commit),
           :ok <- File.rename(temporary, folder(config, source.name)) do
        {:ok, {:cloned, commit}}
      end

    case result do
      {:ok, _} = cloned ->
        cloned

      failure ->
        File.rm_rf(temporary)
        {:error, message(elem(failure, 1))}
    end
  end

  @doc """
  Bring the clone of `source` to the newest commit of its branch, discarding
  local differences. `busy?` is asked just before files change; when it says
  true nothing is changed and the answer is `:busy`.
  """
  @spec update(config(), SourceRules.source(), (-> boolean())) ::
          {:ok, outcome()} | :busy | failure()
  def update(config, source, busy?) do
    path = folder(config, source.name)
    remove_stale_locks(config, path)

    with {:ok, commit} <- fetch(config, path, source),
         {:ok, changes} <- git(config, path, ["status", "--porcelain", "-uno"]) do
      cond do
        changes == "" and head(config, path) == commit -> {:ok, {:unchanged, commit}}
        busy?.() -> :busy
        true -> move_to(config, path, commit)
      end
    end
  end

  defp move_to(config, path, commit) do
    with :ok <- reset(config, path, commit), do: {:ok, {:updated, commit}}
  end

  # Without a branch, HEAD of the remote: its default branch, also after the
  # repository changes which one that is.
  defp fetch(config, path, source) do
    ref = if source.branch, do: "refs/heads/" <> source.branch, else: "HEAD"
    remote = String.replace_prefix(source.url, SourceRules.host(), config.remote_base)
    options = ["--quiet", "--depth", "1", "--no-tags", "--no-recurse-submodules"]

    with {:ok, token} <- token(config, source),
         {:ok, _} <- git(config, path, ["fetch"] ++ options ++ ["--", remote, ref], token),
         :ok <- keep_default_branch(config, path, source, remote, token),
         do: git(config, path, ["rev-parse", "--verify", "FETCH_HEAD^{commit}"])
  end

  # `fetch` does not tell which branch HEAD is. A remote whose HEAD is no
  # branch names none, and an empty name is kept.
  defp keep_default_branch(_config, _path, %{branch: branch}, _remote, _token) when branch != nil,
    do: :ok

  defp keep_default_branch(config, path, _source, remote, token) do
    with {:ok, output} <-
           git(config, path, ["ls-remote", "--symref", "--", remote, "HEAD"], token) do
      name =
        case Regex.run(~r{^ref: refs/heads/(\S+)\tHEAD$}m, output) do
          [_, name] -> name
          nil -> ""
        end

      with {:ok, _} <- git(config, path, ["config", "--local", @default_branch, name]), do: :ok
    end
  end

  defp token(_config, %{credential: nil}), do: {:ok, nil}
  defp token(config, %{credential: name}), do: Credentials.fetch(config.credentials, name)

  defp reset(config, path, commit) do
    with {:ok, _} <- git(config, path, ["reset", "--quiet", "--hard", commit]), do: :ok
  end

  # A Git command killed with the daemon leaves its lock files, and every
  # later command would fail on them. One older than the time limit belongs
  # to no running command of ours.
  defp remove_stale_locks(config, path) do
    oldest = System.os_time(:second) - config.time_limit_s - @kill_after_s

    [".git/*.lock", ".git/refs/**/*.lock"]
    |> Enum.flat_map(&Path.wildcard(Path.join(path, &1)))
    |> Enum.filter(&older?(&1, oldest))
    |> Enum.each(&File.rm/1)
  end

  defp older?(file, time) do
    match?({:ok, %{mtime: mtime}} when mtime < time, File.stat(file, time: :posix))
  end

  defp git(config, path, args, token \\ nil) do
    # Without the detach settings, `fetch` can leave a clean-up of the
    # repository running behind it, outside the time limit.
    # An empty credential.helper clears the configured ones.
    settings =
      Enum.flat_map(
        ["gc.autoDetach=false", "maintenance.autoDetach=false", "credential.helper="],
        &["-c", &1]
      )

    limit = ["-k", "#{@kill_after_s}", "#{config.time_limit_s}"]

    case System.cmd("timeout", limit ++ ["git", "-C", path] ++ settings ++ args,
           stderr_to_stdout: true,
           env: environment(config) ++ password(config, token)
         ) do
      {output, 0} -> {:ok, output |> hide(token) |> String.trim()}
      {_, code} when code in [124, 137] -> {:error, "stopped after #{config.time_limit_s} s"}
      {output, _} -> {:error, output |> hide(token) |> explain(token)}
    end
  rescue
    # When the process cannot be started, the stack trace holds its
    # environment, the token included: it must not reach a crash report.
    error in [ErlangError, ArgumentError] ->
      {:error, "Git cannot be started: #{Exception.message(error)}"}
  end

  # GIT_CEILING_DIRECTORIES: a folder that is no repository must not lead Git
  # to one above it.
  defp environment(config) do
    [
      {"GIT_TERMINAL_PROMPT", "0"},
      {"GIT_ALLOW_PROTOCOL", URI.parse(config.remote_base).scheme},
      {"GIT_CEILING_DIRECTORIES", config.root},
      {"LC_ALL", "C"}
      | Enum.map(@traces, &{&1, nil})
    ]
  end

  # Without a token Git has nobody to ask, and fails instead of waiting.
  defp password(_config, nil), do: [{"GIT_ASKPASS", nil}, {"SSH_ASKPASS", nil}]

  defp password(config, %Token{value: value}) do
    remote = URI.parse(config.remote_base)

    [
      {"GIT_ASKPASS", Application.app_dir(:giulia, "priv/git_askpass.sh")},
      {"GIULIA_GIT_SCHEME", remote.scheme},
      {"GIULIA_GIT_HOST", remote.authority},
      {"GIULIA_GIT_TOKEN", value}
    ]
  end

  defp hide(output, nil), do: output
  defp hide(output, %Token{value: value}), do: String.replace(output, value, "[token]")

  # GitHub does not tell a missing repository from a private one.
  defp explain(output, token) do
    if output =~
         ~r/could not read (Username|Password)|Authentication failed|repository .* not found|returned error: 40[13]/i,
       do: {:refused, refusal(token)},
       else:
         output |> String.replace_invalid() |> String.trim() |> String.slice(-@max_message..-1)
  end

  defp refusal(nil),
    do: "no access: the address is wrong, or the repository is private and needs a token"

  defp refusal(_token),
    do: "no access: the address is wrong, or the token is not valid or not permitted to read it"

  defp message({:refused, _message} = refused), do: refused
  defp message(reason) when is_binary(reason), do: reason
  defp message(reason) when is_atom(reason), do: List.to_string(:file.format_error(reason))
end
