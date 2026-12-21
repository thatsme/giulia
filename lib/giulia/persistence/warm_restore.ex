defmodule Giulia.Persistence.WarmRestore do
  @moduledoc """
  Startup warm-restore from L2 (CubDB) into L1 (ETS).

  The L1 ETS tables (`Giulia.Context.Store`, `Giulia.Knowledge.Store`)
  are in-memory and start empty on every BEAM boot. L2 (per-project
  CubDB) persists to disk and survives restarts. Without this module,
  `GET /api/projects` returns an empty list after `docker compose
  restart` until the user triggers a scan — which re-reads the
  filesystem and re-builds L1 from source, slower and heavier than
  reading the L2 cache.

  Flow on startup:

    1. Enumerate candidate project roots (the container's `/projects`
       dir plus `GIULIA_PROJECTS_PATH` if set).
    2. For each project, check whether the role-specific CubDB
       directory exists on disk. Skip if absent (avoids the side
       effect of `Persistence.Store.get_db/1` creating an empty dir).
    3. Call `Loader.restore_graph/1` and `Loader.restore_metrics/1`
       for each surviving project, then `Loader.load_project/1` to put
       the cached ASTs of unchanged files back into L1. Only then is the
       project reported ready: the AST-backed endpoints
       (`/api/index/modules`, `module_details`, callbacks, the behaviour
       count in `stats`) and the freshness check read that L1 AST data,
       so it must be there before the project is.
    4. If the AST cache has stale or new files, or cannot be used
       (no entries, incompatible schema or build), start a normal
       non-forced scan. It re-parses what changed and rebuilds the
       graph, which would otherwise describe the files as they were
       before the restart.

  The work runs in `handle_info(:run, _)` (scheduled from `init/1`
  via `send/2`) so the supervisor start isn't blocked on I/O.
  """
  use GenServer

  require Logger

  alias Giulia.Context.Indexer
  alias Giulia.Knowledge.Store, as: KnowledgeStore
  alias Giulia.Persistence.Loader

  # ============================================================================
  # Public API
  # ============================================================================

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__)
  end

  @doc """
  Current restore status. Returns a map with `:status` (`:pending` |
  `:done`), `:restored` (list of project paths where restore_graph
  succeeded), and `:attempted` (total projects considered).
  """
  @spec status() :: map()
  def status do
    GenServer.call(__MODULE__, :status)
  end

  @doc """
  Synchronously restore the given list of project paths. Used by
  tests to bypass filesystem discovery and by `handle_info(:run,
  _)` after it discovers projects from disk. Returns the list of
  projects where `restore_graph/1` succeeded.
  """
  @spec run_for([String.t()]) :: [String.t()]
  def run_for(project_paths) when is_list(project_paths) do
    Enum.reduce(project_paths, [], fn project, acc ->
      case Loader.restore_graph(project) do
        :ok ->
          # Metrics are best-effort — a restore_graph success with
          # no metrics cache is a valid state (older snapshots).
          _ = Loader.restore_metrics(project)
          # Embeddings too (semantic search, duplicates, style oracle): a
          # project with no changed files gets no scan, so nothing would
          # compute them again. A scan of changed files embeds the project.
          _ = Loader.restore_embeddings(project)
          Logger.info("[WarmRestore] Restored graph for #{project}")
          # The ASTs are in L1 before the project is reported ready: an
          # AST-backed answer (or the freshness check) in between would
          # otherwise read an empty index.
          scan = restore_asts(project)
          mark_indexer_ready(project)
          request_scan(project, scan)
          [project | acc]

        :not_cached ->
          acc
      end
    end)
    |> Enum.reverse()
  end

  # Unchanged files come back from the AST cache. Anything else — stale or
  # new files, or a cache that cannot be used — needs a normal scan, which
  # `request_scan/2` casts after `mark_indexer_ready/1` so the Indexer
  # processes it second. The scan gets the changed files, so it does not
  # check the cache again. A project already being scanned is left to that
  # scan, which checks the cache and restores the unchanged files itself.
  defp restore_asts(project) do
    if Indexer.status(project).status in [:scanning, :building] do
      Logger.info("[WarmRestore] Scan of #{project} already running — AST cache left to it")
      :none
    else
      load_asts(project)
    end
  end

  defp load_asts(project) do
    case Loader.load_project(project) do
      {:ok, []} ->
        :none

      {:ok, changed} ->
        Logger.info(
          "[WarmRestore] #{length(changed)} changed file(s) since the cache for #{project} — scanning"
        )

        {:scan, stale_files: changed}

      {:cold_start, :no_cache} ->
        Logger.info("[WarmRestore] No usable AST cache for #{project} — scanning")
        {:scan, []}
    end
  end

  defp request_scan(_project, :none), do: :ok
  defp request_scan(project, {:scan, opts}), do: Indexer.scan(project, opts)

  # Hydrate the Indexer's per-project state so scan-gated endpoints
  # treat the warm-restored project as `:ready` instead of returning
  # 409 not_indexed. The file count is set before the AST restore runs,
  # so the restored graph's vertex count is used as a proxy. Any positive
  # value satisfies `Helpers.scan_state/1`.
  defp mark_indexer_ready(project) do
    case Process.whereis(Indexer) do
      nil ->
        :ok

      _pid ->
        count = restored_vertex_count(project)
        if count > 0, do: Indexer.register_warm_restored(project, count)
        :ok
    end
  end

  defp restored_vertex_count(project) do
    %{vertices: n} = KnowledgeStore.stats(project)
    n
  rescue
    _ -> 0
  end

  # ============================================================================
  # GenServer callbacks
  # ============================================================================

  @impl true
  def init(_) do
    send(self(), :run)
    {:ok, %{status: :pending, restored: [], attempted: 0}}
  end

  @impl true
  def handle_info(:run, state) do
    started = System.monotonic_time(:millisecond)
    projects = discover_projects()
    restored = run_for(projects)
    elapsed = System.monotonic_time(:millisecond) - started

    Logger.info(
      "[WarmRestore] Completed in #{elapsed}ms: " <>
        "#{length(restored)}/#{length(projects)} projects restored from L2 cache"
    )

    {:noreply, %{state | status: :done, restored: restored, attempted: length(projects)}}
  end

  # Defining handle_info/2 replaces the default `use GenServer` injects:
  # without this clause an unexpected message would crash the server.
  def handle_info(message, state) do
    Logger.warning("[WarmRestore] ignored unexpected message: #{inspect(message, limit: 10)}")
    {:noreply, state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply, state, state}
  end

  # ============================================================================
  # Discovery
  # ============================================================================

  @doc false
  @spec discover_projects() :: [String.t()]
  def discover_projects do
    candidate_project_roots()
    |> Enum.flat_map(&projects_under/1)
    |> Enum.filter(&has_role_cubdb?/1)
    |> Enum.uniq()
  end

  defp candidate_project_roots do
    # `/projects` is the canonical container mount point (see
    # `Giulia.Core.PathMapper`). Honor `GIULIA_PROJECTS_PATH` too so
    # non-container runs still warm-restore.
    ["/projects", System.get_env("GIULIA_PROJECTS_PATH")]
    |> Enum.filter(&is_binary/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.filter(&File.dir?/1)
    |> Enum.uniq()
  end

  defp projects_under(root) do
    case File.ls(root) do
      {:ok, entries} ->
        entries
        |> Enum.map(&Path.join(root, &1))
        |> Enum.filter(&File.dir?/1)

      {:error, _} ->
        []
    end
  end

  # Check whether the project has a CubDB directory for the current
  # role. Mirrors `Persistence.Store.cubdb_dir/1` so we only consider
  # projects that our running role can actually open.
  defp has_role_cubdb?(project_path) do
    role = Giulia.Role.role()

    dir_name =
      if role == :standalone, do: "cubdb", else: "cubdb_#{role}"

    cubdb_path = Path.join([project_path, ".giulia", "cache", dir_name])
    File.dir?(cubdb_path)
  end
end
