defmodule Giulia.Context.Indexer do
  @moduledoc """
  Background GenServer for AST scanning.

  The "Brain" of Giulia - scans the project folder
  and stores AST metadata in Context.Store.

  Uses Task.async_stream for parallel processing.

  IMPORTANT: Ignores heavy directories by default:
  - node_modules (50k+ files)
  - _build (Elixir build artifacts)
  - deps (Elixir dependencies)
  - .git (version control)
  - .elixir_ls (language server cache)
  - cover (test coverage)

  This is critical for performance, especially on Windows/WSL2
  where cross-filesystem I/O is expensive.
  """
  use GenServer

  require Logger

  # Directories to ALWAYS ignore (performance critical)
  @ignore_dirs ~w(
    node_modules
    _build
    deps
    .git
    .elixir_ls
    .hex
    cover
    priv/static/assets
    __pycache__
    .venv
    venv
    target
    dist
    build
    out
    .next
    .nuxt
  )

  @type scan_status :: :idle | :scanning | :building | :empty | :failed

  # `:error` is present only when `status` is `:failed`.
  @type project_status :: %{
          required(:status) => scan_status(),
          required(:last_scan) => DateTime.t() | nil,
          required(:file_count) => non_neg_integer(),
          optional(:error) => String.t()
        }
  @type indexer_status :: %{
          required(:project_path) => String.t() | nil,
          required(:status) => scan_status(),
          required(:last_scan) => DateTime.t() | nil,
          required(:file_count) => non_neg_integer(),
          optional(:error) => String.t(),
          optional(:compile) => compile_result(),
          optional(:refreshing) => refresh_info() | nil,
          optional(:last_refresh) => map()
        }

  @typedoc "A refresh in progress: when it started."
  @type refresh_info :: %{started_at: DateTime.t()}

  # Outcome of the last xref compile (`ensure_compiled/1`) of a project in
  # this daemon's lifetime. "failed" means the xref call edges in the graph
  # come from BEAM files of an earlier compile, if any exist.
  @type compile_result :: %{
          status: String.t(),
          exit_code: integer() | nil,
          output: String.t() | nil,
          at: DateTime.t() | nil
        }

  @compile_not_run %{status: "not_run", exit_code: nil, output: nil, at: nil}

  # File patterns to ignore
  @ignore_patterns [
    ~r/\.beam$/,
    ~r/\.pyc$/,
    ~r/\.class$/,
    ~r/\.o$/,
    ~r/\.so$/,
    ~r/\.dll$/,
    ~r/\.min\.js$/,
    ~r/\.map$/,
    ~r/lock\.json$/,
    ~r/yarn\.lock$/,
    ~r/package-lock\.json$/,
    ~r/mix\.lock$/
  ]

  # Client API

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__)
  end

  @doc """
  Trigger a full project scan.

  ## Options

    * `:force` (boolean, default false) — when true, bypass the L2 warm-cache
      short-circuit and always cold-extract from disk. Use this after editing
      the extractor or graph builder to make sure the next scan reflects the
      new code; otherwise stale cached ASTs / graphs / metrics would survive.
    * `:stale_files` (list of paths) — for a caller that has already
      checked the L2 cache with `Giulia.Persistence.Loader.load_project/1`,
      which puts the unchanged files back into L1: a non-forced scan
      re-indexes only these files instead of checking the cache again.
  """
  @spec scan(String.t(), keyword()) :: :ok
  def scan(project_path, opts \\ []) do
    GenServer.cast(__MODULE__, {:scan, project_path, opts})
  end

  @doc """
  `scan/2`, synchronously, returning what was started: `:scanning` (a
  scan; the project answers 409 until it completes), `:refreshing` (a
  refresh of an indexed project, which keeps answering from its current
  index meanwhile; see `refresh` below), `:in_progress` (a scan or refresh
  of the project is already running; the request is ignored) or
  `:no_project_root`.

  A request without `force` for a project that is indexed and idle is a
  refresh: the files that changed are parsed aside, the project is
  compiled and its graph built from the current ASTs plus the staged ones,
  and only then are the ASTs, the file list and the graph written, as one
  change of the index generation (`Giulia.Context.Generation`). Until that
  moment every answer comes from the previous, consistent index. A refresh
  that fails before writing leaves the previous index in place
  (`last_refresh` in the status says why); one that dies while writing
  leaves the project `failed` and starts a forced scan.
  """
  @spec request_scan(String.t(), keyword()) ::
          :scanning | :refreshing | :in_progress | :no_project_root
  def request_scan(project_path, opts \\ []) do
    GenServer.call(__MODULE__, {:scan, project_path, opts})
  end

  @doc """
  What a scan request for `project_path` reports: the scan or refresh it
  started, or for an ignored request the one already running.
  """
  @spec scan_started(String.t(), keyword()) :: String.t() | {:error, :no_project_root}
  def scan_started(project_path, opts) do
    case request_scan(project_path, opts) do
      :no_project_root -> {:error, :no_project_root}
      :in_progress -> if status(project_path)[:refreshing], do: "refreshing", else: "scanning"
      started -> Atom.to_string(started)
    end
  end

  @doc """
  Forget `project_path`, whose folder is about to be deleted: it is reported
  as never scanned. `:in_progress`, and nothing forgotten, while a scan or
  refresh of it runs.
  """
  @spec forget(String.t()) :: :ok | :in_progress
  def forget(project_path), do: GenServer.call(__MODULE__, {:forget, project_path})

  @doc """
  Alias for scan/1 - used by ProjectContext.
  """
  @spec index_path(String.t()) :: :ok
  def index_path(project_path), do: scan(project_path)

  @doc """
  Trigger a scan of a single file.
  """
  @spec scan_file(String.t()) :: :ok
  def scan_file(file_path) do
    GenServer.cast(__MODULE__, {:scan_file, file_path})
  end

  @doc """
  Alias for scan_file/1 - used by ProjectContext.
  """
  @spec index_file(String.t()) :: :ok
  def index_file(file_path), do: scan_file(file_path)

  @doc """
  Get the indexing status. Without a path, returns the last-active project's status
  (backward compatible). With a path, returns that project's status.
  """
  @spec status() :: indexer_status()
  def status, do: GenServer.call(__MODULE__, :status)

  @spec status(String.t()) :: indexer_status()
  def status(project_path), do: GenServer.call(__MODULE__, {:status, project_path})

  @doc """
  The source files a scan of `project_path` indexes: every `.ex`/`.exs`
  under its scan roots (`Giulia.Context.ScanConfig`), ignored folders
  excluded, plus `mix.exs`.
  """
  @spec source_files(String.t()) :: [String.t()]
  def source_files(project_path) do
    project_path
    |> find_files_across_roots()
    |> maybe_include_mix_exs(project_path)
  end

  @doc """
  When the project's last successful xref compile started, in POSIX
  seconds; `nil` when none has succeeded since the daemon started. Mix
  compared every source file's content when that compile ran, so the
  `.beam` files reflect any source not modified since this time, whatever
  their own modification time (`Giulia.Knowledge.UndefinedCalls.Compiled`).
  """
  @spec compiled_since(String.t()) :: integer() | nil
  def compiled_since(project_path),
    do: GenServer.call(__MODULE__, {:compiled_since, project_path})

  @doc """
  The recent scans, refreshes and warm restores of `project_path`, newest
  first (`Giulia.Context.ScanLog`).
  """
  @spec scan_history(String.t()) :: [Giulia.Context.ScanLog.entry()]
  def scan_history(project_path),
    do: GenServer.call(__MODULE__, {:scan_history, project_path})

  @doc """
  Status report enriched with the L2 Merkle cache_status (`"warm" |
  "cold" | "no_project"`). Single source of truth for both the HTTP
  `GET /api/index/status` route and the MCP `index_status` tool.
  With a project, also carries `compile_coverage`
  (`Giulia.Context.ScanConfig.compile_coverage/1`), `compile`, the
  outcome of the project's last xref compile (`t:compile_result/0`),
  `enrichments`, the external-tool ingests of the project
  (`Giulia.Enrichment.Reader.ingests/1`), and
  `freshness`, how far the index is behind the files on disk
  (`Giulia.Context.Freshness.report/1`; `nil` while the project is not
  indexed or is being scanned).

  When `path` is `nil`, returns the global Indexer.status/0; when given,
  resolves via PathMapper before consulting the Indexer + Loader cache.
  """
  @spec status_with_cache(String.t() | nil) :: map()
  def status_with_cache(path) do
    base_status =
      case path do
        nil ->
          status()

        raw ->
          raw
          |> Giulia.Core.PathMapper.resolve_path()
          |> status()
      end

    Map.merge(base_status, cache_payload(base_status.project_path))
  end

  defp cache_payload(nil), do: %{cache_status: "no_project"}

  defp cache_payload(project_path) do
    merkle_root =
      case Giulia.Persistence.Loader.cached_merkle_root(project_path) do
        {:ok, hash} -> String.slice(Base.encode16(hash, case: :lower), 0, 12)
        :not_cached -> nil
      end

    %{
      cache_status: if(merkle_root, do: "warm", else: "cold"),
      merkle_root: merkle_root,
      compile_coverage: Giulia.Context.ScanConfig.compile_coverage(project_path),
      freshness: Giulia.Context.Freshness.report(project_path),
      enrichments: Giulia.Enrichment.Reader.ingests(project_path),
      toolchain: Giulia.Context.Toolchain.report(project_path)
    }
  end

  @doc """
  Mark a project as already indexed from a prior daemon lifetime.

  Called by `Persistence.WarmRestore` after restoring the L1 graph from L2
  CubDB so that scan-gated endpoints (`Helpers.scan_state/1`) classify the
  project as `:ready` instead of `:not_indexed`. Without this, warm-restored
  projects 409 on every scan-dependent endpoint until re-scanned.

  `last_scan` stays `nil` — we don't have the original scan timestamp.
  """
  @spec register_warm_restored(String.t(), non_neg_integer()) :: :ok
  def register_warm_restored(project_path, file_count)
      when is_binary(project_path) and is_integer(file_count) and file_count > 0 do
    GenServer.cast(__MODULE__, {:register_warm_restored, project_path, file_count})
  end

  # Server Callbacks

  @impl true
  @spec init(term()) :: {:ok, map()}
  def init(_) do
    # Per-project state: %{project_path => %{status, last_scan, file_count}}
    # tasks: %{task_ref => project_path} for the scan / post-scan task that
    # currently owns each project's status (see track_task/3).
    # compiled_since: %{project_path => posix seconds}, the start of the
    # last successful compile (see compiled_since/1).
    # compiles: %{project_path => compile_result()}, kept apart from
    # `projects` because scan transitions replace a project's status map
    # whole, while a compile outcome stays true until the next compile.
    # changes: %{project_path => count} of the changes open on a project's
    # index (see Giulia.Context.Generation).
    Giulia.Context.Generation.close_all_open()

    {:ok,
     %{
       projects: %{},
       last_project: nil,
       tasks: %{},
       compiles: %{},
       compiled_since: %{},
       changes: %{},
       # refreshes: %{task_ref => project_path}; committing: projects whose
       # refresh is writing its result (see run_refresh/2).
       refreshes: %{},
       committing: MapSet.new(),
       # scan_log: the recent scans of each project (see scan_history/1).
       scan_log: Giulia.Context.ScanLog.new()
     }}
  end

  defp status_reply(state, project_path) do
    state
    |> get_project_status(project_path)
    |> Map.put(:project_path, project_path)
    |> Map.put(:compile, Map.get(state.compiles, project_path, @compile_not_run))
  end

  defp get_project_status(state, project_path) do
    Map.get(state.projects, project_path, %{status: :idle, last_scan: nil, file_count: 0})
  end

  # A project's index is being changed from the start of a scan to its
  # final status (`idle`, `empty` or `failed`): the index generation follows
  # the status, so every path out of a scan closes the change it opened.
  defp put_project_status(state, project_path, project_state) do
    was_changing? = get_project_status(state, project_path).status in [:scanning, :building]
    changing? = project_state.status in [:scanning, :building]

    state =
      cond do
        changing? and not was_changing? ->
          open_change(state, project_path)

        was_changing? and not changing? ->
          state
          |> close_change(project_path)
          |> log_finish(project_path, project_state)

        true ->
          state
      end

    %{
      state
      | projects: Map.put(state.projects, project_path, project_state),
        last_project: project_path
    }
  end

  defp open_change(state, project_path) do
    open = Map.get(state.changes, project_path, 0)
    if open == 0, do: Giulia.Context.Generation.advance(project_path)
    %{state | changes: Map.put(state.changes, project_path, open + 1)}
  end

  defp close_change(state, project_path) do
    case Map.get(state.changes, project_path, 0) do
      0 ->
        state

      1 ->
        Giulia.Context.Generation.advance(project_path)
        %{state | changes: Map.delete(state.changes, project_path)}

      open ->
        %{state | changes: Map.put(state.changes, project_path, open - 1)}
    end
  end

  defp log_start(state, project_path, kind),
    do: %{state | scan_log: Giulia.Context.ScanLog.start(state.scan_log, project_path, kind)}

  # A scan ends at its final status.
  defp log_finish(state, project_path, project_state) do
    outcome =
      case project_state.status do
        :idle -> "ok"
        other -> Atom.to_string(other)
      end

    scan_log =
      Giulia.Context.ScanLog.finish(
        state.scan_log,
        project_path,
        outcome,
        project_state.file_count,
        project_state[:error]
      )

    %{state | scan_log: scan_log}
  end

  defp log_refresh(state, project_path, last_refresh) do
    scan_log =
      Giulia.Context.ScanLog.finish(
        state.scan_log,
        project_path,
        last_refresh.status,
        Map.get(last_refresh, :reindexed, 0),
        last_refresh[:error]
      )

    %{state | scan_log: scan_log}
  end

  @impl true
  @spec handle_cast(term(), map()) :: {:noreply, map()}
  def handle_cast({:scan, project_path, opts}, state) do
    {_started, state} = decide_scan(state, project_path, opts)
    {:noreply, state}
  end

  # Backward compat: callers using the old 2-tuple cast pattern.
  def handle_cast({:scan, project_path}, state) do
    handle_cast({:scan, project_path, []}, state)
  end

  @impl true
  def handle_cast({:register_warm_restored, project_path, file_count}, state) do
    if scan_in_progress?(state, project_path) do
      # The running scan owns the status; reporting :idle now would claim
      # a finished project while it is still being built.
      {:noreply, state}
    else
      project_state = %{status: :idle, last_scan: nil, file_count: file_count}
      scan_log = Giulia.Context.ScanLog.restored(state.scan_log, project_path, file_count)

      {:noreply, put_project_status(%{state | scan_log: scan_log}, project_path, project_state)}
    end
  end

  @impl true
  def handle_cast({:scan_file, file_path, project_path}, state) do
    {:noreply, scan_one_file(state, project_path, file_path)}
  end

  # Legacy compat: scan_file without project_path uses last_project
  @impl true
  def handle_cast({:scan_file, file_path}, state) do
    project_path = state.last_project || File.cwd!()
    {:noreply, scan_one_file(state, project_path, file_path)}
  end

  def handle_cast({:change_done, project_path}, state) do
    {:noreply, close_change(state, project_path)}
  end

  @impl true
  def handle_cast({:scan_complete, project_path}, state) do
    # The scan task finished extracting ASTs — but the post-scan
    # pipeline (`mix compile` + Knowledge.Store.rebuild + embedding
    # generation) is heavy and historically ran inside this callback,
    # blocking the GenServer mailbox for tens of seconds. During that
    # window any `Indexer.status/1` GenServer.call would queue and
    # hit the 5s default timeout, the caller would crash, and docker
    # healthcheck eventually restarted the container.
    #
    # Fix: surface the post-scan work as `:building` immediately, hand
    # the heavy work off to a supervised Task, and have it cast back
    # `:scan_complete_done` when done. Status queries always return
    # instantly from cached state.
    stats = Giulia.Context.Store.stats(project_path)

    if stats.ast_files == 0 do
      Logger.warning(
        "[Indexer] Scan of #{project_path} completed with 0 indexed files — " <>
          "project appears empty or all files were filtered. Status set to :empty."
      )

      project_state = %{
        status: :empty,
        last_scan: DateTime.utc_now(),
        file_count: 0
      }

      {:noreply, put_project_status(state, project_path, project_state)}
    else
      Logger.info(
        "Scan complete for #{project_path}. Indexed #{stats.ast_files} files. " <>
          "Building graph..."
      )

      project_state = %{
        status: :building,
        last_scan: DateTime.utc_now(),
        file_count: stats.ast_files
      }

      new_state = put_project_status(state, project_path, project_state)

      task =
        Task.Supervisor.async_nolink(Giulia.TaskSupervisor, fn ->
          run_post_scan_pipeline(project_path)
          GenServer.cast(__MODULE__, {:scan_complete_done, project_path})
        end)

      {:noreply, track_task(new_state, task, project_path)}
    end
  end

  @impl true
  def handle_cast({:compile_result, project_path, result, started_at}, state) do
    compiled_since =
      case result do
        %{status: "ok"} -> Map.put(state.compiled_since, project_path, started_at)
        _ -> state.compiled_since
      end

    {:noreply,
     %{
       state
       | compiles: Map.put(state.compiles, project_path, result),
         compiled_since: compiled_since
     }}
  end

  # Final transition: post-scan pipeline finished, project is ready.
  @impl true
  def handle_cast({:scan_complete_done, project_path}, state) do
    project_state =
      get_project_status(state, project_path)
      |> Map.put(:status, :idle)

    Logger.info("Build complete for #{project_path}. Project ready.")
    Giulia.Context.Freshness.invalidate(project_path)
    {:noreply, put_project_status(state, project_path, project_state)}
  end

  # Backward compat: old :scan_complete without project_path
  @impl true
  def handle_cast(:scan_complete, state) do
    if state.last_project do
      handle_cast({:scan_complete, state.last_project}, state)
    else
      Logger.warning("scan_complete received with no project context — ignoring")
      {:noreply, state}
    end
  end

  # A scan or post-scan task returned normally: its cast already moved the
  # project on, so only the monitor needs dropping.
  @impl true
  def handle_info({ref, result}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    case Map.pop(state.refreshes, ref) do
      {nil, _refreshes} ->
        {:noreply, %{state | tasks: Map.delete(state.tasks, ref)}}

      {project_path, refreshes} ->
        {:noreply, finish_refresh(%{state | refreshes: refreshes}, project_path, result)}
    end
  end

  # A task died before replying (raise, exit, kill). If it still owns its
  # project's status, the project would otherwise stay :scanning/:building
  # forever and every scan-gated endpoint would 409 until a daemon restart.
  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.refreshes, ref) do
      {nil, _refreshes} ->
        task_down(state, ref, reason)

      {project_path, refreshes} ->
        refresh_down(%{state | refreshes: refreshes}, project_path, reason)
    end
  end

  # Defining handle_info/2 replaces the default `use GenServer` injects:
  # without this clause an unexpected message would crash the server.
  def handle_info(message, state) do
    Logger.warning("[Indexer] ignored unexpected message: #{inspect(message, limit: 10)}")
    {:noreply, state}
  end

  defp task_down(state, ref, reason) do
    case Map.pop(state.tasks, ref) do
      {nil, _tasks} ->
        # Superseded by a newer task for the same project — not ours to report.
        {:noreply, state}

      {project_path, tasks} ->
        error = Exception.format_exit(reason)

        Logger.error(
          "[Indexer] Scan task for #{project_path} died: #{error}. " <>
            "Status set to :failed — re-run the scan."
        )

        project_state =
          get_project_status(state, project_path)
          |> Map.put(:status, :failed)
          |> Map.put(:error, error)

        {:noreply, put_project_status(%{state | tasks: tasks}, project_path, project_state)}
    end
  end

  defp finish_refresh(state, project_path, result) do
    last_refresh =
      case result do
        {:refreshed, counts} -> Map.merge(%{status: "ok", at: DateTime.utc_now()}, counts)
        :unchanged -> %{status: "unchanged", at: DateTime.utc_now()}
      end

    Logger.info("Refresh of #{project_path}: #{inspect(last_refresh)}")
    put_refresh_result(state, project_path, last_refresh)
  end

  # Died before writing: the previous index is intact and keeps answering.
  # Died while writing: the index may be half written, so the project
  # answers 409 (failed, then scanning) and a forced scan rebuilds it from
  # the files. The scan opens its change before the refresh's is closed,
  # so the generation stays odd throughout.
  defp refresh_down(state, project_path, reason) do
    error = Exception.format_exit(reason)

    if MapSet.member?(state.committing, project_path) do
      Logger.error(
        "[Indexer] Refresh of #{project_path} died while writing: #{error}. " <>
          "Rebuilding the index with a forced scan."
      )

      state
      |> Map.update!(:committing, &MapSet.delete(&1, project_path))
      |> log_refresh(project_path, %{status: "failed", error: "died while writing: #{error}"})
      |> put_project_status(project_path, %{
        status: :failed,
        error: "refresh died while writing: #{error}",
        last_scan: nil,
        file_count: 0
      })
      |> start_scan(project_path, true, nil)
      |> close_change(project_path)
      |> then(&{:noreply, &1})
    else
      Logger.error("[Indexer] Refresh of #{project_path} failed: #{error}")

      last_refresh = %{status: "failed", error: error, at: DateTime.utc_now()}
      {:noreply, put_refresh_result(state, project_path, last_refresh)}
    end
  end

  defp put_refresh_result(state, project_path, last_refresh) do
    state = log_refresh(state, project_path, last_refresh)

    project_state =
      state
      |> get_project_status(project_path)
      |> Map.delete(:refreshing)
      |> Map.put(:last_refresh, last_refresh)

    put_project_status(state, project_path, project_state)
  end

  # Runs in the refresh task. Nothing is written to the index until the
  # graph of the new state is built: parse aside, compile, build, then
  # write everything inside one change of the index generation.
  defp run_refresh(project_path, files) do
    files = files || refresh_candidates(project_path)

    {staged, deleted} =
      files
      |> Task.async_stream(fn file -> {file, process_file(file)} end,
        max_concurrency: System.schedulers_online(),
        timeout: 30_000
      )
      |> Enum.reduce({%{}, []}, fn
        {:ok, {file, {:ok, ast, fingerprint}}}, {staged, deleted} ->
          {Map.put(staged, file, {ast, fingerprint}), deleted}

        {:ok, {file, {:error, :enoent}}}, {staged, deleted} ->
          {staged, [file | deleted]}

        {:ok, {file, {:error, reason}}}, acc ->
          Logger.warning("Refresh: failed to index #{file}: #{inspect(reason)}")
          acc

        {:exit, reason}, acc ->
          Logger.error("Refresh: parse task crashed: #{inspect(reason)}")
          acc
      end)

    if staged == %{} and deleted == [] do
      :unchanged
    else
      build_and_commit(project_path, staged, deleted)
    end
  end

  defp refresh_candidates(project_path) do
    %{changed: changed, added: added, deleted: deleted} =
      Giulia.Context.Freshness.changes(project_path)

    changed ++ added ++ deleted
  end

  defp build_and_commit(project_path, staged, deleted) do
    started_at = System.os_time(:second)
    result = compile_result(ensure_compiled(project_path))
    GenServer.cast(__MODULE__, {:compile_result, project_path, result, started_at})

    asts =
      project_path
      |> Giulia.Context.Store.all_asts()
      |> Map.drop(deleted)
      |> Map.merge(Map.new(staged, fn {file, {ast, _fingerprint}} -> {file, ast} end))

    graph = Giulia.Knowledge.Builder.build_graph(asts)

    files =
      project_path
      |> find_files_across_roots()
      |> maybe_include_mix_exs(project_path)

    :ok = GenServer.call(__MODULE__, {:refresh_commit, project_path, :open})

    Enum.each(staged, fn {file, {ast, fingerprint}} ->
      Giulia.Context.Store.put_ast(project_path, file, ast, fingerprint)
    end)

    Enum.each(deleted, &Giulia.Context.Store.delete_ast(project_path, &1))
    Giulia.Context.Store.put_project_files(project_path, files)
    # The freshness check reads fingerprints from L2: they must be there
    # before the change closes, or the new index looks behind its files.
    Giulia.Persistence.Writer.flush_now(project_path)
    :ok = Giulia.Knowledge.Store.publish(project_path, graph)
    Giulia.Context.Freshness.invalidate(project_path)

    :ok =
      GenServer.call(__MODULE__, {:refresh_commit, project_path, {:close, map_size(asts)}})

    Giulia.Intelligence.SemanticIndex.embed_project(project_path)

    {:refreshed, %{reindexed: map_size(staged), removed: length(deleted)}}
  end

  # A refresh counts as in progress too: one scan or refresh per project.
  defp scan_in_progress?(state, project_path) do
    project = get_project_status(state, project_path)
    project.status in [:scanning, :building] or Map.get(project, :refreshing) != nil
  end

  defp indexed_and_idle?(state, project_path) do
    match?(%{status: :idle, file_count: n} when n > 0, get_project_status(state, project_path))
  end

  defp decide_scan(state, project_path, opts) do
    force? = Keyword.get(opts, :force, false)

    cond do
      # One scan per project at a time. Requests arrive one by one through
      # this mailbox, so check-and-start is atomic; the status is the lock,
      # released when the scan or post-scan task ends (:DOWN included).
      scan_in_progress?(state, project_path) ->
        Logger.info(
          "Scan of #{project_path} already in progress — request ignored" <>
            if(force?, do: " (force=true)", else: "")
        )

        {:in_progress, state}

      not valid_project_root?(project_path) ->
        Logger.error(
          "SCAN REFUSED: No project root marker found at #{project_path}. " <>
            "Expected one of: #{Enum.join(Giulia.Config.DispatchInvariants.project_markers(), ", ")}"
        )

        {:no_project_root, state}

      not force? and indexed_and_idle?(state, project_path) ->
        {:refreshing, start_refresh(state, project_path, Keyword.get(opts, :stale_files))}

      true ->
        {:scanning, start_scan(state, project_path, force?, Keyword.get(opts, :stale_files))}
    end
  end

  defp start_refresh(state, project_path, files) do
    Logger.info("Refreshing #{project_path} (the current index keeps answering)")

    project_state =
      state
      |> get_project_status(project_path)
      |> Map.put(:refreshing, %{started_at: DateTime.utc_now()})

    task =
      Task.Supervisor.async_nolink(Giulia.TaskSupervisor, fn ->
        run_refresh(project_path, files)
      end)

    state
    |> log_start(project_path, "refresh")
    |> put_project_status(project_path, project_state)
    |> Map.update!(:refreshes, &Map.put(&1, task.ref, project_path))
  end

  defp start_scan(state, project_path, force?, stale_files) do
    Logger.info(
      "Starting project scan: #{project_path}#{if force?, do: " (force=true)", else: ""}"
    )

    new_state =
      state
      |> log_start(project_path, if(force?, do: "forced scan", else: "scan"))
      |> put_project_status(project_path, %{
        status: :scanning,
        last_scan: nil,
        file_count: 0
      })

    # All scan work runs in a supervised task: the warm-start staleness
    # check reads every project file and the restores are heavy, and the
    # GenServer must stay free to answer status calls meanwhile.
    # Monitored (async_nolink) so a task that dies never leaves the
    # project stuck in :scanning — see handle_info({:DOWN, ...}).
    task =
      Task.Supervisor.async_nolink(Giulia.TaskSupervisor, fn ->
        run_scan(project_path, force?, stale_files)
        GenServer.cast(__MODULE__, {:scan_complete, project_path})
      end)

    track_task(new_state, task, project_path)
  end

  # A forced scan bypasses the warm cache so extractor changes take effect.
  # Given stale files, the caller has already checked the cache.
  defp run_scan(project_path, true, _stale_files), do: do_scan(project_path)
  defp run_scan(project_path, false, nil), do: warm_or_cold_scan(project_path)

  defp run_scan(project_path, false, stale_files) when is_list(stale_files),
    do: do_incremental_scan(project_path, stale_files)

  # The newest task for a project owns its status; older ones for the same
  # project are forgotten so their late :DOWN cannot clobber a newer scan.
  defp track_task(state, %Task{ref: ref}, project_path) do
    tasks =
      state.tasks
      |> Map.reject(fn {_ref, path} -> path == project_path end)
      |> Map.put(ref, project_path)

    %{state | tasks: tasks}
  end

  # Heavy follow-up work run inside Task.Supervisor — must NOT block
  # the Indexer GenServer. ensure_compiled may run `mix compile`
  # (seconds-to-tens-of-seconds), Knowledge.Store.rebuild walks every
  # file's AST building the property graph, embed_project spawns
  # async embedding generation. A failure crashes only this task: the
  # Indexer's :DOWN handler then reports the project :failed with the
  # reason, instead of marking it :idle as if the build had succeeded.
  @spec run_post_scan_pipeline(String.t()) :: :ok
  defp run_post_scan_pipeline(project_path) do
    # Drain any pending AST writes BEFORE downstream stages read L2
    # (verifiers, debug tooling). Without this, `verify_l2.check=ast`
    # immediately after scan_complete reports L1>L2 because the
    # writer's 100ms debounce window may still hold the tail of the
    # extraction's `persist_ast` casts.
    Giulia.Persistence.Writer.flush_now(project_path)

    started_at = System.os_time(:second)
    result = compile_result(ensure_compiled(project_path))
    GenServer.cast(__MODULE__, {:compile_result, project_path, result, started_at})

    Giulia.Knowledge.Store.rebuild(project_path)
    Giulia.Intelligence.SemanticIndex.embed_project(project_path)
    :ok
  end

  @impl true
  @spec handle_call(term(), GenServer.from(), map()) :: {:reply, term(), map()}
  def handle_call({:scan, project_path, opts}, _from, state) do
    {started, state} = decide_scan(state, project_path, opts)
    {:reply, started, state}
  end

  # A refresh writes its result as one change of the index generation,
  # opened and closed here: the Indexer stays the generation's only writer.
  def handle_call({:refresh_commit, project_path, :open}, _from, state) do
    state = open_change(state, project_path)
    {:reply, :ok, %{state | committing: MapSet.put(state.committing, project_path)}}
  end

  def handle_call({:refresh_commit, project_path, {:close, file_count}}, _from, state) do
    project_state =
      state
      |> get_project_status(project_path)
      |> Map.merge(%{file_count: file_count, last_scan: DateTime.utc_now()})

    state =
      state
      |> close_change(project_path)
      |> Map.update!(:committing, &MapSet.delete(&1, project_path))
      |> put_project_status(project_path, project_state)

    {:reply, :ok, state}
  end

  def handle_call({:status, project_path}, _from, state) do
    {:reply, status_reply(state, project_path), state}
  end

  def handle_call({:forget, project_path}, _from, state) do
    if scan_in_progress?(state, project_path) do
      {:reply, :in_progress, state}
    else
      {:reply, :ok,
       %{
         state
         | projects: Map.delete(state.projects, project_path),
           compiles: Map.delete(state.compiles, project_path),
           compiled_since: Map.delete(state.compiled_since, project_path)
       }}
    end
  end

  def handle_call({:scan_history, project_path}, _from, state) do
    {:reply, Giulia.Context.ScanLog.entries(state.scan_log, project_path), state}
  end

  def handle_call({:compiled_since, project_path}, _from, state) do
    {:reply, Map.get(state.compiled_since, project_path), state}
  end

  def handle_call(:status, _from, state) do
    # Backward compat: return last-active project's status
    case state.last_project do
      nil ->
        {:reply, %{project_path: nil, status: :idle, last_scan: nil, file_count: 0}, state}

      path ->
        {:reply, status_reply(state, path), state}
    end
  end

  # Private

  # Non-forced scan: restore from the L2 cache when every file is fresh,
  # re-scan only stale files, or scan everything when there is no cache.
  defp warm_or_cold_scan(project_path) do
    case Giulia.Persistence.Loader.load_project(project_path) do
      {:ok, []} ->
        Logger.info("Warm start: all files cached, skipping scan for #{project_path}")
        Giulia.Persistence.Loader.restore_graph(project_path)
        Giulia.Persistence.Loader.restore_metrics(project_path)
        Giulia.Persistence.Loader.restore_embeddings(project_path)

      {:ok, stale_files} ->
        Logger.info(
          "Warm start: #{length(stale_files)} stale files to re-scan for #{project_path}"
        )

        do_incremental_scan(project_path, stale_files)

      {:cold_start, :no_cache} ->
        do_scan(project_path)
    end
  end

  defp do_incremental_scan(project_path, stale_files) do
    Logger.info("Incremental scan: re-indexing #{length(stale_files)} files")

    stale_files
    |> Task.async_stream(
      fn file -> {file, process_file(file)} end,
      max_concurrency: System.schedulers_online(),
      timeout: 30_000
    )
    |> Enum.each(fn
      {:ok, {file, result}} -> store_result(project_path, file, result)
      {:exit, reason} -> Logger.error("Task crashed: #{inspect(reason)}")
    end)

    # Update project files list (merge cached + stale)
    all_files =
      project_path
      |> find_files_across_roots()
      |> maybe_include_mix_exs(project_path)

    Giulia.Context.Store.put_project_files(project_path, all_files)
    Logger.info("Incremental scan complete: #{length(stale_files)} files re-indexed")
  end

  defp do_scan(project_path) do
    roots = Giulia.Context.ScanConfig.absolute_roots(project_path)

    if roots != [] do
      Giulia.Context.Store.clear_asts(project_path)

      files =
        project_path
        |> find_files_across_roots()
        |> maybe_include_mix_exs(project_path)

      Logger.info("Found #{length(files)} Elixir files to scan across roots: #{inspect(roots)}")

      files
      |> Task.async_stream(
        fn file -> {file, process_file(file)} end,
        max_concurrency: System.schedulers_online(),
        timeout: 30_000
      )
      |> Enum.each(fn
        {:ok, {file, result}} -> store_result(project_path, file, result)
        {:exit, reason} -> Logger.error("Task crashed: #{inspect(reason)}")
      end)

      # Store the master file list in ETS — SearchCode reads from here, not disk
      Giulia.Context.Store.put_project_files(project_path, files)
      Logger.info("Stored #{length(files)} project files in ETS file registry")
    else
      Logger.warning(
        "No configured source roots exist under #{project_path} " <>
          "(checked: #{inspect(Giulia.Context.ScanConfig.source_roots())})"
      )
    end
  end

  defp find_elixir_files(path) do
    path
    |> Path.join("**/*.{ex,exs}")
    |> Path.wildcard()
    |> Enum.reject(&should_ignore?/1)
  end

  # Walk every configured source root under a project and return the
  # flat, deduplicated list of Elixir source files. Entries that don't
  # exist are dropped by ScanConfig.absolute_roots/1; remaining entries
  # may be directories (walked recursively) or individual .ex/.exs files
  # (included as-is).
  defp find_files_across_roots(project_path) do
    project_path
    |> Giulia.Context.ScanConfig.absolute_roots()
    |> Enum.flat_map(fn entry ->
      cond do
        File.dir?(entry) ->
          find_elixir_files(entry)

        File.regular?(entry) and String.ends_with?(entry, [".ex", ".exs"]) and
            not should_ignore?(entry) ->
          [entry]

        true ->
          []
      end
    end)
    |> Enum.uniq()
  end

  # mix.exs lives at the project root (outside lib/) but defines the top-level
  # application module (`mod: {Foo.Application, []}`) and referenced modules.
  # Including it in the scan lets the graph see those references.
  defp maybe_include_mix_exs(files, project_path) do
    mix_path = Path.join(project_path, "mix.exs")
    if File.exists?(mix_path), do: [mix_path | files], else: files
  end

  defp should_ignore?(file_path) do
    # Check if path contains any ignored directory. `@ignore_dirs` may
    # hold single-segment entries ("node_modules") OR multi-segment
    # entries ("priv/static/assets"). For single-segment entries a split-
    # and-match is enough; for multi-segment entries we need to look for
    # the slash-wrapped substring because Path.split would never produce
    # a single part equal to a compound path.
    path_parts = Path.split(file_path)

    dir_ignored =
      Enum.any?(@ignore_dirs, fn ignored_dir ->
        if String.contains?(ignored_dir, "/") do
          String.contains?(file_path, "/" <> ignored_dir <> "/") or
            String.ends_with?(file_path, "/" <> ignored_dir)
        else
          ignored_dir in path_parts
        end
      end)

    # Check if file matches any ignored pattern
    pattern_ignored =
      Enum.any?(@ignore_patterns, fn pattern ->
        Regex.match?(pattern, file_path)
      end)

    dir_ignored or pattern_ignored
  end

  @doc """
  Get the list of ignored directories.
  """
  @spec ignored_dirs() :: [String.t()]
  def ignored_dirs, do: @ignore_dirs

  @doc """
  Check if a specific path should be ignored.
  """
  @spec ignored?(String.t()) :: boolean()
  def ignored?(path), do: should_ignore?(path)

  # A single-file update changes the index outside a scan: it is a change
  # of its own, closed when the task ends, whatever its outcome.
  defp scan_one_file(state, project_path, file_path) do
    Task.Supervisor.start_child(Giulia.TaskSupervisor, fn ->
      try do
        store_result(project_path, file_path, process_file(file_path))
      after
        GenServer.cast(__MODULE__, {:change_done, project_path})
      end
    end)

    open_change(state, project_path)
  end

  # A file whose read found it gone leaves the index; a file that failed
  # to parse keeps its previous AST and fingerprint, so it still counts
  # as changed and is retried by the next scan.
  defp store_result(project_path, file_path, {:ok, ast_data, fingerprint}) do
    Giulia.Context.Store.put_ast(project_path, file_path, ast_data, fingerprint)
  end

  defp store_result(project_path, file_path, {:error, :enoent}) do
    Logger.info("Removed from the index (file deleted): #{file_path}")
    Giulia.Context.Store.delete_ast(project_path, file_path)
  end

  defp store_result(_project_path, file_path, {:error, reason}) do
    Logger.warning("Failed to index #{file_path}: #{inspect(reason)}")
  end

  # Stat, then read once, then parse and hash those same bytes: the
  # fingerprint stored with the AST always describes the version parsed.
  # Taking the modification time before the read means an edit landing
  # after it changes the time on disk; the read time lets a check tell an
  # edit made in the same second as the read (see Context.Freshness).
  defp process_file(file_path) do
    # Wrap in try/rescue to prevent one bad file from crashing the whole scan
    try do
      with {:ok, %File.Stat{mtime: mtime}} <- File.stat(file_path),
           read_at = System.os_time(:second),
           {:ok, source} <- File.read(file_path),
           {:ok, info} <- Giulia.AST.Processor.analyze_source(source, file_path) do
        {:ok, info, %{mtime: mtime, hash: :crypto.hash(:sha256, source), read_at: read_at}}
      else
        {:error, :enoent} = gone ->
          gone

        {:error, reason} = error ->
          Logger.warning("EXTRACT FAILED: #{Path.basename(file_path)} -> #{inspect(reason)}")
          error
      end
    rescue
      e ->
        Logger.warning("AST parse error in #{file_path}: #{Exception.message(e)}")
        {:error, {:parse_error, Exception.message(e)}}
    catch
      :exit, reason ->
        Logger.warning("AST parse exit in #{file_path}: #{inspect(reason)}")
        {:error, {:parse_exit, reason}}
    end
  end

  defp compile_result(outcome) do
    {status, exit_code, output} =
      case outcome do
        :ok -> {"ok", 0, nil}
        :skipped -> {"skipped", nil, nil}
        {:error, exit_code, output} -> {"failed", exit_code, output}
      end

    %{status: status, exit_code: exit_code, output: output, at: DateTime.utc_now()}
  end

  @spec ensure_compiled(String.t()) :: :ok | :skipped | {:error, integer() | nil, String.t()}
  defp ensure_compiled(project_path) do
    mix_file = Path.join(project_path, "mix.exs")

    cond do
      not File.exists?(mix_file) ->
        :skipped

      self_scan?(project_path) ->
        # The currently-running BEAM was launched (via `mix test`) from
        # this same source tree. Spawning a `mix deps.get` + `mix compile`
        # subprocess here creates a recursive Mix invocation that shares
        # `mix.lock`, `deps/`, and `.fetch` markers with the outer
        # process. On ARM64 / OrbStack with concurrent EXLA work this
        # was observed to SIGSEGV the BEAM (exit 139) right after xref
        # finishes — the inner Mix's writes to `deps/` and the outer's
        # ongoing compilation overlap unsafely. The outer Mix has
        # already produced BEAMs; `Knowledge.Builder.beam_directory/1`
        # falls back to `Mix.Project.build_path/0` for self-scans.
        Logger.info(
          "[Indexer] Skipping sub-mix compile for self-scan of #{project_path} " <>
            "— outer mix process already compiled this source"
        )

        :skipped

      true ->
        do_ensure_compiled(project_path)
    end
  end

  @doc false
  # For `Giulia.Compiled.Comparison` only: no scan compiles for dev.
  @spec compile_for_dev(String.t()) ::
          {:ok, String.t()} | {:error, integer() | nil, String.t()}
  def compile_for_dev(project_path) do
    with :ok <- do_ensure_compiled(project_path, "dev"),
         do: {:ok, giulia_build_path(project_path, "dev")}
  end

  defp do_ensure_compiled(project_path, env \\ "test") do
    build_path = giulia_build_path(project_path, env)

    # deps.get and compile see the same env: this project's own deps and
    # build folders, never the daemon's (MIX_DEPS_PATH / MIX_BUILD_PATH in
    # the daemon's env) or another project's. deps.get marks what it
    # fetches under MIX_BUILD_PATH; run with any other build path, those
    # marks never reach this compile.
    mix_env = [
      {"MIX_ENV", env},
      {"MIX_BUILD_PATH", build_path},
      {"MIX_DEPS_PATH", giulia_deps_path(project_path)}
    ]

    with_compile_lock(project_path, fn ->
      fetch_and_compile(project_path, build_path, mix_env)
    end)
  end

  defp fetch_and_compile(project_path, build_path, mix_env) do
    lock_file = Path.join(project_path, "mix.lock")
    original_lock = read_lock(lock_file)

    Logger.info("Compiling #{project_path} for xref analysis (build: #{build_path})")

    {outcome, lock_after_deps_get} =
      try do
        run_mix(project_path, build_path, mix_env, lock_file)
      rescue
        e ->
          Logger.warning("Failed to compile #{project_path}: #{Exception.message(e)}")
          {{:error, nil, Exception.message(e)}, original_lock}
      end

    restore_lock(lock_file, original_lock, lock_after_deps_get)
    outcome
  end

  defp run_mix(project_path, build_path, mix_env, lock_file) do
    # Always run `mix deps.get`. Mix considers a dep "not available" if
    # its tracking state (mix.lock registration, .fetch markers) is out
    # of sync with the filesystem, even when deps/<name>/ is populated
    # from a prior partial checkout. The previous `File.dir?("deps")`
    # guard treated a half-populated deps/ as "done" and skipped the
    # reconcile, which made `mix compile` fail with "Unchecked
    # dependencies" and xref quietly never run. deps.get is idempotent
    # and <1s when up-to-date; always-run costs little and closes the
    # gap.
    Logger.info("Fetching deps for #{project_path}...")

    {deps_output, deps_exit} =
      System.cmd("mix", ["deps.get"], cd: project_path, stderr_to_stdout: true, env: mix_env)

    if deps_exit != 0 do
      Logger.warning(
        "mix deps.get failed for #{project_path} (exit #{deps_exit}): " <>
          String.slice(deps_output, 0, 500)
      )
    end

    lock_after_deps_get = read_lock(lock_file)

    # MIX_ENV=test so test-only elixirc_paths (test/support) get BEAMs too;
    # paths that only :dev compiles are reported by compile_coverage/1.
    log_compile_coverage(project_path)

    # `mix compile`, which also stores what the compiler resolved.
    {output, exit_code} =
      Giulia.Compiled.Records.mix_compile(project_path, build_path, mix_env)

    outcome =
      if exit_code == 0 do
        app_name = infer_app_name(project_path)
        ebin = Path.join([build_path, "lib", app_name, "ebin"])

        beam_count =
          if File.dir?(ebin),
            do: ebin |> File.ls!() |> Enum.count(&String.ends_with?(&1, ".beam")),
            else: 0

        Logger.info("Compiled #{project_path} successfully (#{beam_count} BEAM files in #{ebin})")

        :ok
      else
        # Mix prints the error last, after any dependency compile lines.
        excerpt = String.slice(output, max(String.length(output) - 500, 0), 500)
        Logger.warning("Compilation failed for #{project_path} (exit #{exit_code}): #{excerpt}")
        {:error, exit_code, excerpt}
      end

    {outcome, lock_after_deps_get}
  end

  # `mix deps.get` rewrites mix.lock when a dependency is not locked yet or
  # when the daemon's Hex writes the entries differently. The analysed
  # project's files are not the daemon's to change: the lock is put back
  # (or removed, if deps.get created it) once the compile is done. It is
  # not put back right after deps.get, where the compile would see a lock
  # that does not match the fetched dependencies. If the lock no longer
  # holds what deps.get wrote, something else changed it meanwhile (a
  # `mix deps.get` on the host) and it is left alone.
  defp read_lock(lock_file) do
    case File.read(lock_file) do
      {:ok, content} -> content
      {:error, :enoent} -> :absent
      {:error, reason} -> {:error, reason}
    end
  end

  defp restore_lock(_lock_file, same, same), do: :ok

  defp restore_lock(lock_file, {:error, reason}, _after_deps_get) do
    Logger.warning("mix.lock at #{lock_file} was unreadable (#{inspect(reason)}); left as is")
  end

  defp restore_lock(lock_file, original, after_deps_get) do
    case read_lock(lock_file) do
      ^after_deps_get ->
        put_back_lock(lock_file, original)

      ^original ->
        :ok

      _other ->
        Logger.warning(
          "mix.lock at #{lock_file} changed during the xref compile, not by its deps.get; left as is"
        )
    end
  end

  defp put_back_lock(lock_file, :absent) do
    case File.rm(lock_file) do
      :ok -> Logger.info("Removed the mix.lock the xref deps.get created at #{lock_file}")
      {:error, reason} -> Logger.warning("Could not remove #{lock_file}: #{inspect(reason)}")
    end
  end

  defp put_back_lock(lock_file, content) do
    case File.write(lock_file, content) do
      :ok -> Logger.info("Restored mix.lock at #{lock_file} after the xref deps.get changed it")
      {:error, reason} -> Logger.warning("Could not restore #{lock_file}: #{inspect(reason)}")
    end
  end

  # Worker and monitor compile the same projects, often at the same moment,
  # and both deps.get runs write the same mix.lock: without turns, one node
  # can snapshot the lock the other just rewrote and "restore" that. The
  # fetch, compile and restore of a project are one critical section across
  # both nodes, held as a directory on the shared /tmp/giulia_build volume
  # (mkdir is atomic). The holder writes its identity (node name and a token
  # drawn once per boot) into the directory: a node that finds a lock held
  # by its own name from another boot knows its previous run died holding it
  # (a container restarted mid-compile) and takes it over at once. A lock
  # held by another node is taken over only after
  # @compile_lock_stale_seconds, for a node that never came back.
  @compile_lock_stale_seconds 3600
  @compile_lock_poll_ms 500
  @compile_lock_owner "owner"

  defp with_compile_lock(project_path, fun) do
    dir = compile_lock_path(project_path)
    File.mkdir_p(Path.dirname(dir))
    held = acquire_compile_lock(dir, project_path, false)

    try do
      fun.()
    after
      if held == :locked, do: release_compile_lock(dir)
    end
  end

  defp release_compile_lock(dir) do
    File.rm(Path.join(dir, @compile_lock_owner))
    File.rmdir(dir)
  end

  @doc false
  # This node's identity in a compile lock: its name and a token drawn once
  # per boot of the VM.
  @spec compile_lock_identity() :: String.t()
  def compile_lock_identity do
    token =
      case :persistent_term.get({__MODULE__, :boot_token}, nil) do
        nil ->
          token = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
          :persistent_term.put({__MODULE__, :boot_token}, token)
          token

        token ->
          token
      end

    "#{node()} #{token}"
  end

  @doc false
  @spec compile_lock_path(String.t()) :: String.t()
  def compile_lock_path(project_path) do
    Path.join(["/tmp/giulia_build", "locks", project_key(project_path)])
  end

  @doc """
  The answer of `fun`, run while no node can compile the project, or
  `:in_progress` at once when one is compiling it.
  """
  @spec unless_compiling(String.t(), (-> result)) :: result | :in_progress when result: term()
  def unless_compiling(project_path, fun) do
    dir = compile_lock_path(project_path)

    if File.dir?(dir) and not held_by_earlier_boot?(dir) and not compile_lock_stale?(dir),
      do: :in_progress,
      else: with_compile_lock(project_path, fun)
  end

  @doc "The folders with the project's compiled files and fetched dependencies, of every node."
  @spec compiled_folders(String.t()) :: [String.t()]
  def compiled_folders(project_path) do
    Enum.flat_map(["targets", "deps"], fn kind ->
      Path.wildcard(Path.join(["/tmp/giulia_build", kind, project_key(project_path) <> "*"]))
    end)
  end

  defp acquire_compile_lock(dir, project_path, waiting?) do
    case File.mkdir(dir) do
      :ok ->
        File.write(Path.join(dir, @compile_lock_owner), compile_lock_identity())
        :locked

      {:error, :eexist} ->
        clear_or_wait_for_lock(dir, project_path, waiting?)
        acquire_compile_lock(dir, project_path, true)

      {:error, reason} ->
        Logger.warning(
          "Compile lock #{dir} unavailable (#{inspect(reason)}); compiling #{project_path} without it"
        )

        :unlocked
    end
  end

  # The lock folder exists: take it over when its owner is gone (an earlier
  # boot of this node, or a stale lock), otherwise wait one poll interval.
  defp clear_or_wait_for_lock(dir, project_path, waiting?) do
    cond do
      held_by_earlier_boot?(dir) ->
        Logger.warning(
          "Taking over compile lock #{dir} for #{project_path}: " <>
            "held by an earlier run of this node, which died holding it"
        )

        File.rm_rf(dir)

      compile_lock_stale?(dir) ->
        Logger.warning("Removing abandoned compile lock #{dir} for #{project_path}")
        File.rm_rf(dir)

      waiting? ->
        Process.sleep(@compile_lock_poll_ms)

      true ->
        Logger.info("Waiting for another node's compile of #{project_path} (#{dir})")
        Process.sleep(@compile_lock_poll_ms)
    end
  end

  # Same node name, different boot token. A lock without an owner (being
  # created this instant, or left by an older build) is not ours to judge.
  defp held_by_earlier_boot?(dir) do
    [name | _] = String.split(compile_lock_identity(), " ")

    case File.read(Path.join(dir, @compile_lock_owner)) do
      {:ok, owner} ->
        owner != compile_lock_identity() and
          match?([^name, _token], String.split(String.trim(owner), " "))

      {:error, _} ->
        false
    end
  end

  defp compile_lock_stale?(dir) do
    case File.stat(dir, time: :posix) do
      {:ok, %{mtime: mtime}} -> System.os_time(:second) - mtime > @compile_lock_stale_seconds
      {:error, _} -> false
    end
  end

  defp log_compile_coverage(project_path) do
    case Giulia.Context.ScanConfig.compile_coverage(project_path) do
      %{complete: true} ->
        :ok

      %{missing_paths: missing, reason: reason} ->
        Logger.warning(
          "[Indexer] MIX_ENV=test compile of #{project_path} is incomplete: #{reason}" <>
            if(missing == [], do: "", else: " (#{Enum.join(missing, ", ")})")
        )
    end
  end

  # Worker and monitor share the /tmp/giulia_build volume and compile the
  # same projects, often at the same moment: each role gets its own
  # folders, as each gets its own CubDB (`Persistence.Store`).
  @doc false
  @spec giulia_build_path(String.t(), String.t()) :: String.t()
  def giulia_build_path(project_path, env \\ "test") do
    # One build per MIX_ENV; the analyses read the one for test. The parent
    # folder belongs to this project alone: `mix deps.get` clears the build
    # marks of what it fetches in every folder beside MIX_BUILD_PATH, which
    # breaks a compile running there.
    target = project_key(project_path) <> role_suffix()
    Path.join(["/tmp/giulia_build", "targets", target, env])
  end

  @doc false
  @spec giulia_deps_path(String.t()) :: String.t()
  def giulia_deps_path(project_path) do
    Path.join(["/tmp/giulia_build", "deps", project_key(project_path) <> role_suffix()])
  end

  defp project_key(project_path) do
    :crypto.hash(:md5, project_path)
    |> Base.encode16(case: :lower)
    |> String.slice(0, 12)
  end

  defp role_suffix do
    case Giulia.Role.role() do
      :standalone -> ""
      role -> "-#{role}"
    end
  end

  # True when `project_path` resolves to the same source tree as the
  # currently-running BEAM's working directory. Used to short-circuit
  # the recursive sub-mix compile in `ensure_compiled/1` (and to pick
  # the right BEAM directory in `Knowledge.Builder.beam_directory/1`).
  #
  # In a release/prod context the daemon is launched with
  # `cwd != project_path`, so this returns `false` and the normal
  # per-project sub-mix path is used. Under `mix test` against the
  # Giulia codebase scanning `/projects/Giulia`, it returns `true`.
  @doc false
  @spec self_scan?(String.t()) :: boolean()
  def self_scan?(project_path) when is_binary(project_path) do
    case File.cwd() do
      {:ok, cwd} ->
        Path.expand(project_path) == Path.expand(cwd)

      _ ->
        false
    end
  end

  def self_scan?(_), do: false

  defp infer_app_name(project_path) do
    mix_path = Path.join(project_path, "mix.exs")

    case File.read(mix_path) do
      {:ok, content} ->
        case Regex.run(~r/app:\s*:(\w+)/, content) do
          [_, name] -> name
          _ -> Path.basename(project_path)
        end

      _ ->
        Path.basename(project_path)
    end
  end

  @doc """
  List the filenames that identify a directory as a project root.
  Public so the HTTP layer can report expected markers in 422 errors.
  """
  @spec project_markers() :: [String.t()]
  def project_markers, do: Giulia.Config.DispatchInvariants.project_markers()

  @doc """
  Returns true iff `path` is a binary pointing at a directory that
  contains at least one of `project_markers/0`. Public so the HTTP
  layer can validate upfront and reject with 422 instead of
  accepting a cast that the scan handler will silently refuse.
  """
  @spec valid_project_root?(term()) :: boolean()
  def valid_project_root?(nil), do: false

  def valid_project_root?(path) when is_binary(path) do
    Enum.any?(Giulia.Config.DispatchInvariants.project_markers(), fn marker ->
      File.exists?(Path.join(path, marker))
    end)
  end

  def valid_project_root?(_), do: false
end
