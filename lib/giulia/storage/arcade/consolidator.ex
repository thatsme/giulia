defmodule Giulia.Storage.Arcade.Consolidator do
  @moduledoc """
  Periodic pruning of the ArcadeDB graph history.

  Each scan snapshots the current build's CALLS / DEPENDS_ON edges into
  ArcadeDB, and `Client.delete_edges_for_build/3` only replaces the edges of
  that same build. Every 30 minutes this process deletes, for each project,
  the edges older than the retention window
  (`ScanConfig.arcade_history_builds/0`, default 10 builds), so the history
  does not grow without limit.
  """

  use GenServer

  require Logger

  alias Giulia.Storage.Arcade.Client

  # 30 minutes
  @default_interval_ms 30 * 60 * 1_000

  # ---------------------------------------------------------------------------
  # Client API
  # ---------------------------------------------------------------------------

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Trigger a consolidation cycle manually."
  @spec consolidate() :: :ok
  def consolidate do
    GenServer.cast(__MODULE__, :consolidate)
  end

  @doc "Get the current consolidation status."
  @spec status() :: map()
  def status do
    GenServer.call(__MODULE__, :status)
  end

  # ---------------------------------------------------------------------------
  # Server callbacks
  # ---------------------------------------------------------------------------

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval, @default_interval_ms)

    state = %{
      interval: interval,
      last_run: nil,
      run_count: 0,
      last_result: nil
    }

    # Don't run immediately — wait for the first indexing pass to populate data
    schedule_next(interval)

    Logger.info("[Arcade.Consolidator] Started, interval: #{div(interval, 60_000)}m")
    {:ok, state}
  end

  @impl true
  def handle_info(:consolidate, state) do
    new_state = run_consolidation(state)
    schedule_next(state.interval)
    {:noreply, new_state}
  end

  # Defining handle_info/2 replaces the default `use GenServer` injects:
  # without this clause an unexpected message would crash the server.
  def handle_info(message, state) do
    Logger.warning(
      "[Arcade.Consolidator] ignored unexpected message: #{inspect(message, limit: 10)}"
    )

    {:noreply, state}
  end

  @impl true
  def handle_cast(:consolidate, state) do
    new_state = run_consolidation(state)
    {:noreply, new_state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply, state, state}
  end

  # ---------------------------------------------------------------------------
  # Consolidation logic
  # ---------------------------------------------------------------------------

  defp run_consolidation(state) do
    case Client.health() do
      {:ok, _} ->
        Logger.info("[Arcade.Consolidator] Running consolidation cycle #{state.run_count + 1}")
        start = System.monotonic_time(:millisecond)

        retention = Giulia.Context.ScanConfig.arcade_history_builds()

        result =
          case Client.list_projects() do
            {:ok, project_rows} ->
              pruned =
                project_rows
                |> Enum.map(fn row -> row["project"] || row[:project] end)
                |> Enum.reject(&(&1 in [nil, ""]))
                |> Enum.map(fn project -> {project, prune_old_builds(project, retention)} end)
                |> Map.new()

              %{status: :ok, retention: retention, pruned: pruned}

            {:error, reason} ->
              %{status: :error, retention: retention, error: inspect(reason)}
          end

        elapsed = System.monotonic_time(:millisecond) - start
        Logger.info("[Arcade.Consolidator] Cycle complete in #{elapsed}ms — #{inspect(result)}")

        %{
          state
          | last_run: DateTime.utc_now(),
            run_count: state.run_count + 1,
            last_result: result
        }

      {:error, reason} ->
        Logger.debug("[Arcade.Consolidator] ArcadeDB unavailable, skipping: #{inspect(reason)}")
        state
    end
  end

  @doc """
  Prune CALLS + DEPENDS_ON edges in ArcadeDB for `project` whose
  `build_id` is older than the most recent `retention` builds.

  Behavior:
    * `retention` < 3 is rejected: at least 3 builds are always kept.
    * If the project has fewer builds than the retention window,
      nothing is pruned.
    * The cutoff is `keep_from = Nth-newest build_id`; the SQL
      delete uses `build_id < keep_from`, so the Nth-newest is kept.

  Returns a summary map: `%{kept, pruned, keep_from, calls, depends_on}`
  on success, `%{kept: 0, pruned: 0, error: ...}` on lookup failure,
  or `%{kept: N, pruned: 0}` when no pruning was needed.
  """
  @spec prune_old_builds(String.t(), pos_integer()) :: map()
  def prune_old_builds(project, retention)
      when is_binary(project) and is_integer(retention) and retention >= 3 do
    case Client.list_builds(project) do
      {:ok, builds} when is_list(builds) and builds != [] ->
        build_ids =
          builds
          |> Enum.map(fn row -> row["build_id"] || row[:build_id] end)
          |> Enum.reject(&is_nil/1)
          |> Enum.sort(:desc)

        if length(build_ids) <= retention do
          %{kept: length(build_ids), pruned: 0}
        else
          keep_from = Enum.at(build_ids, retention - 1)

          calls_result = Client.delete_edges_older_than("CALLS", project, keep_from)
          deps_result = Client.delete_edges_older_than("DEPENDS_ON", project, keep_from)

          %{
            kept: retention,
            pruned: length(build_ids) - retention,
            keep_from: keep_from,
            calls: result_status(calls_result),
            depends_on: result_status(deps_result)
          }
        end

      {:ok, []} ->
        %{kept: 0, pruned: 0}

      {:error, reason} ->
        %{kept: 0, pruned: 0, error: inspect(reason)}
    end
  end

  defp result_status({:ok, _}), do: :ok
  defp result_status({:error, reason}), do: {:error, reason}

  defp schedule_next(interval) do
    Process.send_after(self(), :consolidate, interval)
  end
end
