defmodule Giulia.Context.LiveReindex do
  @moduledoc """
  Live re-indexing: refreshes a project the client is working with once
  its files have stopped changing, so answers catch up with edits without
  a manual `POST /api/index/scan`.

  File events from the host do not reach the container on every platform,
  so this polls. Only *active* projects are polled: those named by a REST
  request or MCP tool call within `active_minutes` (`touch/1`). Every
  `poll_seconds`, for each active project that is indexed, idle and not
  being refreshed, it computes the files behind the index with the uncached
  `Giulia.Context.Freshness.changes_with_report/1` (which also stores the
  result as the project's freshness report, so requests are answered from
  this walk) and a signature of them (each path with its modification time
  and size). A refresh is requested from the
  Indexer when the signature is non-empty and identical over `quiet_polls`
  consecutive polls: a save burst, a checkout or a formatter run is one
  refresh. The Indexer decides (one scan or refresh per project), so this
  process never changes the index itself.

  A refresh is not requested twice for the same signature: a file that
  fails to parse stays behind the index, and is retried only once it
  changes again.

  Configuration: `priv/config/live_reindex.json` (`enabled`,
  `poll_seconds`, `quiet_polls`, `active_minutes`), overridable through the
  `:giulia, :live_reindex` application environment (the test environment
  turns the poller off). `reload/1` reads the configuration again (after an
  edit of the file from the monitor interface): the new interval applies
  from the next poll, and the poller stops or starts with `enabled`.
  """

  use GenServer

  require Logger

  alias Giulia.Context.{Freshness, Indexer}

  @activity_table :giulia_live_reindex_activity

  @type signature :: [{String.t(), term()}]

  # ============================================================================
  # Public API
  # ============================================================================

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Record that `project_path` was named by a request now. Cheap (one ETS
  write); a no-op before the poller has started or for a missing path.
  """
  @spec touch(String.t() | nil, atom()) :: :ok
  def touch(project_path, table \\ @activity_table)

  def touch(project_path, table) when is_binary(project_path) and project_path != "" do
    if :ets.whereis(table) != :undefined do
      :ets.insert(table, {project_path, System.monotonic_time(:millisecond)})
    end

    :ok
  end

  def touch(_project_path, _table), do: :ok

  @doc """
  Read the configuration again (file, application environment, start
  options) and apply it. Returns the configuration now in use.
  """
  @spec reload(GenServer.server()) :: {:ok, map()}
  def reload(server \\ __MODULE__), do: GenServer.call(server, :reload)

  @doc """
  One poll step for one project, as a pure decision. `pending` is the
  signature seen at the previous poll and how many consecutive polls saw
  it; `refreshed` the signature a refresh was last requested for.

  Returns `{:refresh, pending}`, `{:wait, pending}` or `{:clear, nil}`
  (nothing behind the index, or nothing new since the last refresh).
  """
  @spec step(signature(), {signature(), pos_integer()} | nil, signature() | nil, pos_integer()) ::
          {:refresh | :wait, {signature(), pos_integer()} | nil} | {:clear, nil}
  def step([], _pending, _refreshed, _quiet_polls), do: {:clear, nil}
  def step(signature, _pending, signature, _quiet_polls), do: {:clear, nil}

  def step(signature, {signature, seen}, _refreshed, quiet_polls) do
    if seen + 1 >= quiet_polls,
      do: {:refresh, nil},
      else: {:wait, {signature, seen + 1}}
  end

  def step(signature, _pending, _refreshed, quiet_polls) do
    if quiet_polls <= 1, do: {:refresh, nil}, else: {:wait, {signature, 1}}
  end

  # ============================================================================
  # Server
  # ============================================================================

  @impl true
  def init(opts) do
    config = config(opts)
    table = Keyword.get(opts, :table, @activity_table)

    if :ets.whereis(table) == :undefined do
      :ets.new(table, [:named_table, :public, :set, write_concurrency: true])
    end

    state = %{
      config: config,
      # Kept to read the configuration again on reload/1
      opts: opts,
      # The pending :poll, so a reload never leaves two timers running
      timer: nil,
      table: table,
      # project_path => {signature, consecutive polls}
      pending: %{},
      # project_path => signature a refresh was last requested for
      refreshed: %{}
    }

    {:ok, start_polling(state)}
  end

  @impl true
  def handle_call(:reload, _from, state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    state = start_polling(%{state | config: config(state.opts), timer: nil})
    {:reply, {:ok, state.config}, state}
  end

  @impl true
  def handle_info(:poll, %{config: %{enabled: false}} = state),
    do: {:noreply, %{state | timer: nil}}

  def handle_info(:poll, state) do
    state = Enum.reduce(active_projects(state), prune(state), &poll_project/2)
    {:noreply, %{state | timer: schedule(state.config)}}
  end

  # Defining handle_info/2 replaces the default `use GenServer` injects:
  # without this clause an unexpected message would crash the server.
  def handle_info(message, state) do
    Logger.warning("[LiveReindex] ignored unexpected message: #{inspect(message, limit: 10)}")
    {:noreply, state}
  end

  defp start_polling(%{config: %{enabled: false}} = state), do: state

  defp start_polling(%{config: config} = state) do
    Logger.info(
      "[LiveReindex] polling active projects every #{config.poll_ms} ms " <>
        "(refresh after #{config.quiet_polls} unchanged polls)"
    )

    %{state | timer: schedule(config)}
  end

  defp poll_project(project_path, state) do
    case Indexer.status(project_path) do
      %{status: :idle, file_count: n} = status when n > 0 ->
        if Map.get(status, :refreshing), do: state, else: check(project_path, state)

      _ ->
        forget(state, project_path)
    end
  end

  defp check(project_path, state) do
    signature = signature(Freshness.changes_with_report(project_path))

    case step(
           signature,
           state.pending[project_path],
           state.refreshed[project_path],
           state.config.quiet_polls
         ) do
      {:clear, nil} ->
        if signature == [], do: forget(state, project_path), else: state

      {:wait, pending} ->
        put_in(state.pending[project_path], pending)

      {:refresh, nil} ->
        started = Indexer.request_scan(project_path)

        Logger.info(
          "[LiveReindex] #{length(signature)} file(s) behind the index of #{project_path}, " <>
            "unchanged for #{state.config.quiet_polls} polls: #{started}"
        )

        %{
          state
          | pending: Map.delete(state.pending, project_path),
            refreshed: Map.put(state.refreshed, project_path, signature)
        }
    end
  end

  defp signature(%{changed: changed, added: added, deleted: deleted}) do
    (changed ++ added ++ deleted)
    |> Enum.sort()
    |> Enum.map(fn path ->
      case File.stat(path, time: :posix) do
        {:ok, %{mtime: mtime, size: size}} -> {path, {mtime, size}}
        {:error, _} -> {path, :missing}
      end
    end)
  end

  defp forget(state, project_path) do
    %{
      state
      | pending: Map.delete(state.pending, project_path),
        refreshed: Map.delete(state.refreshed, project_path)
    }
  end

  defp active_projects(state) do
    since = System.monotonic_time(:millisecond) - state.config.active_ms

    state.table
    |> :ets.tab2list()
    |> Enum.filter(fn {_project, at} -> at >= since end)
    |> Enum.map(fn {project, _at} -> project end)
  end

  # Projects not requested for longer than the active window leave the
  # activity table and the poller's state.
  defp prune(state) do
    since = System.monotonic_time(:millisecond) - state.config.active_ms
    :ets.select_delete(state.table, [{{:"$1", :"$2"}, [{:<, :"$2", since}], [true]}])
    active = MapSet.new(active_projects(state))

    %{
      state
      | pending: Map.filter(state.pending, fn {p, _} -> MapSet.member?(active, p) end),
        refreshed: Map.filter(state.refreshed, fn {p, _} -> MapSet.member?(active, p) end)
    }
  end

  defp schedule(config), do: Process.send_after(self(), :poll, config.poll_ms)

  # File values, then the application environment, then the start options.
  defp config(opts) do
    file = read_file()
    env = Application.get_env(:giulia, :live_reindex, [])

    get = fn key, default ->
      Keyword.get(opts, key, Keyword.get(env, key, Map.get(file, Atom.to_string(key), default)))
    end

    %{
      enabled: get.(:enabled, true) == true,
      poll_ms: positive!(get.(:poll_ms, get.(:poll_seconds, 5) * 1_000), :poll_ms),
      quiet_polls: positive!(get.(:quiet_polls, 2), :quiet_polls),
      active_ms: positive!(get.(:active_ms, get.(:active_minutes, 30) * 60_000), :active_ms)
    }
  end

  defp read_file do
    path = Giulia.Config.Files.path("live_reindex.json")

    case File.read(path) do
      {:ok, body} -> Jason.decode!(body)
      {:error, reason} -> raise "LiveReindex: cannot read #{path}: #{inspect(reason)}"
    end
  end

  @doc false
  # The checks applied when the file is read, on an edit before it is
  # saved (`Giulia.Config.Editor`): enabled a boolean, the counts positive.
  @spec check!(String.t()) :: :ok
  def check!(body) do
    file = Jason.decode!(body)

    unless is_boolean(Map.get(file, "enabled", true)),
      do: raise("LiveReindex: enabled must be true or false")

    for key <- ~w(poll_seconds quiet_polls active_minutes),
        Map.has_key?(file, key),
        do: positive!(file[key], key)

    :ok
  end

  defp positive!(value, _key) when is_integer(value) and value > 0, do: value

  defp positive!(value, key),
    do: raise("LiveReindex: #{key} must be a positive integer, got #{inspect(value)}")
end
