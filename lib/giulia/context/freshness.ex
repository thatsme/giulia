defmodule Giulia.Context.Freshness do
  @moduledoc """
  Whether a project's index still matches its source files.

  The index is built by a scan and only changes with the next one; between
  the two, every answer describes the files as they were. This module
  compares the index with the files on disk:

    * **changed** — an indexed file whose modification time differs from
      the one recorded when it was indexed, and whose content hash differs
      too (a file touched without being changed is not reported);
    * **added** — a file the scan would index that is not in the index;
    * **deleted** — an indexed file that no longer exists.

  The file set is the scan's own (`Giulia.Context.Indexer.source_files/1`).
  The recorded fingerprint of each indexed file (modification time, content
  hash, read time) is read from the project's persistent cache, where the
  scan stores it.

  An unchanged modification time proves nothing for a file modified in
  the same second it was read, or just before: file times have one-second
  resolution, so an edit in that second leaves the time as recorded. Such
  a file is compared by content (the "racily clean" rule). The margin of
  `@racy_margin_s` seconds also covers a small clock difference between
  the host that writes the files and the container that reads them.

  A check walks the source folders and stats every file. On a folder
  shared from the host into a container each stat can cost milliseconds
  (5–13 s for about 330 files on a Windows host), so a request never waits
  for a check it could avoid: the report is cached per project, and one
  older than `@ttl_ms` is still answered while a new check runs in the
  background. Only a project with no report for its current index (never
  checked, or a scan of it completed: `invalidate/1`) waits, and requests
  that arrive meanwhile wait for the same check. The live re-index poller
  (`Giulia.Context.LiveReindex`) refreshes the cached report with each of
  its own checks (`changes_with_report/1`). A project that is not
  indexed, or is being scanned, has no report.
  """

  use GenServer

  require Logger

  @table :giulia_index_freshness
  @ttl_ms 15_000
  @sample_size 5
  @racy_margin_s 2

  @type report :: %{
          optional(:refreshing) => boolean(),
          stale: non_neg_integer(),
          changed: non_neg_integer(),
          added: non_neg_integer(),
          deleted: non_neg_integer(),
          sample: [String.t()],
          checked_at: DateTime.t()
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  @doc """
  The freshness report of an indexed project. The cached report of its
  current index is answered at once; when it is older than
  #{div(@ttl_ms, 1000)} s a new check starts in the background. Without
  one the caller waits for a check. `nil` when the project is not indexed,
  a scan of it is running, or the check failed.
  """
  @spec report(String.t() | nil) :: report() | nil
  def report(project_path) when is_binary(project_path) and project_path != "" do
    with %{status: :idle, file_count: n} = status when n > 0 <-
           Giulia.Context.Indexer.status(project_path),
         %{} = report <- current_report(project_path) do
      Map.put(report, :refreshing, Map.get(status, :refreshing) != nil)
    else
      _ -> nil
    end
  end

  def report(_project_path), do: nil

  @doc """
  `changes/1`, uncached, also stored as the project's cached report (as
  long as the index did not change during the check). For a caller that
  walks the files anyway, so the next request is answered from its walk.
  """
  @spec changes_with_report(String.t()) :: %{
          changed: [String.t()],
          added: [String.t()],
          deleted: [String.t()]
        }
  def changes_with_report(project_path) do
    generation = Giulia.Context.Generation.current(project_path)
    changes = changes(project_path)
    store(project_path, generation, to_report(project_path, changes))
    changes
  end

  @doc "Drop the cached report of a project (a scan of it completed)."
  @spec invalidate(String.t()) :: :ok
  def invalidate(project_path) do
    if :ets.whereis(@table) != :undefined, do: :ets.delete(@table, project_path)
    :ok
  end

  @doc """
  Compare the index of `project_path` with its files on disk, uncached.
  `indexed` are the paths in the index; `stored` returns the fingerprint
  recorded for a path when it was indexed: `{mtime, content_hash,
  read_at}`, any of them `nil` when unknown.
  """
  @spec check(
          String.t(),
          [String.t()],
          (String.t() -> {term(), binary() | nil, integer() | nil})
        ) :: report()
  def check(project_path, indexed, stored),
    do: to_report(project_path, changes(project_path, indexed, stored))

  defp to_report(project_path, %{changed: changed, added: added, deleted: deleted}) do
    stale = changed ++ added ++ deleted

    %{
      stale: length(stale),
      changed: length(changed),
      added: length(added),
      deleted: length(deleted),
      sample: Enum.map(Enum.take(stale, @sample_size), &Path.relative_to(&1, project_path)),
      checked_at: DateTime.utc_now()
    }
  end

  @doc """
  The files of `project_path` whose index entry is behind them, uncached:
  changed, added and deleted paths, sorted. This is what a refresh
  re-indexes.
  """
  @spec changes(String.t()) :: %{
          changed: [String.t()],
          added: [String.t()],
          deleted: [String.t()]
        }
  def changes(project_path) do
    changes(project_path, indexed_paths(project_path), stored_lookup(project_path))
  end

  @doc false
  @spec changes(String.t(), [String.t()], (String.t() -> tuple())) :: %{
          changed: [String.t()],
          added: [String.t()],
          deleted: [String.t()]
        }
  def changes(project_path, indexed, stored) do
    on_disk = MapSet.new(Giulia.Context.Indexer.source_files(project_path))
    indexed = MapSet.new(indexed)

    changed =
      indexed
      |> MapSet.intersection(on_disk)
      |> Enum.filter(&changed?(&1, stored.(&1)))
      |> Enum.sort()

    %{
      changed: changed,
      added: on_disk |> MapSet.difference(indexed) |> Enum.sort(),
      deleted: indexed |> MapSet.difference(on_disk) |> Enum.sort()
    }
  end

  @impl true
  def init(_) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    # project_path => %{ref: task ref, waiters: [GenServer.from()]}
    {:ok, %{running: %{}}}
  end

  @impl true
  def handle_call({:await, project_path}, from, state),
    do: {:noreply, start_check(state, project_path, [from])}

  @impl true
  def handle_cast({:check, project_path}, state),
    do: {:noreply, start_check(state, project_path, [])}

  @impl true
  def handle_info({ref, report}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish_check(state, ref, report)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    Logger.warning("[Freshness] check failed: #{inspect(reason)}")
    {:noreply, finish_check(state, ref, nil)}
  end

  # Defining handle_info/2 replaces the default `use GenServer` injects:
  # without this clause an unexpected message would crash the server.
  def handle_info(message, state) do
    Logger.warning("[Freshness] ignored unexpected message: #{inspect(message, limit: 10)}")
    {:noreply, state}
  end

  # One check per project at a time: a request that needs a report while
  # one runs waits for that check instead of walking the files again.
  defp start_check(state, project_path, waiters) do
    case state.running do
      %{^project_path => running} ->
        put_in(state.running[project_path], %{running | waiters: waiters ++ running.waiters})

      _ ->
        task =
          Task.Supervisor.async_nolink(Giulia.TaskSupervisor, fn -> run_check(project_path) end)

        put_in(state.running[project_path], %{ref: task.ref, waiters: waiters})
    end
  end

  defp finish_check(state, ref, report) do
    case Enum.find(state.running, fn {_project, running} -> running.ref == ref end) do
      {project_path, %{waiters: waiters}} ->
        Enum.each(waiters, &GenServer.reply(&1, report))
        %{state | running: Map.delete(state.running, project_path)}

      nil ->
        state
    end
  end

  defp run_check(project_path) do
    generation = Giulia.Context.Generation.current(project_path)
    report = check(project_path, indexed_paths(project_path), stored_lookup(project_path))
    store(project_path, generation, report)
    report
  end

  # A report describes one index generation (Giulia.Context.Generation):
  # it is served only while that generation is current, and a report whose
  # check overlapped a change of the index is returned but not cached.
  defp current_report(project_path) do
    generation = Giulia.Context.Generation.current(project_path)

    case :ets.lookup(@table, project_path) do
      [{_, at, report, ^generation}] ->
        if System.monotonic_time(:millisecond) - at >= @ttl_ms,
          do: GenServer.cast(__MODULE__, {:check, project_path})

        report

      _ ->
        GenServer.call(__MODULE__, {:await, project_path}, :infinity)
    end
  end

  defp store(project_path, generation, report) do
    if Giulia.Context.Generation.stable?(project_path, generation) do
      :ets.insert(
        @table,
        {project_path, System.monotonic_time(:millisecond), report, generation}
      )
    end

    :ok
  end

  defp indexed_paths(project_path),
    do: Map.keys(Giulia.Context.Store.all_asts(project_path))

  defp stored_lookup(project_path) do
    case Giulia.Persistence.Store.get_db(project_path) do
      {:ok, db} ->
        fn path ->
          {CubDB.get(db, {:mtime, path}), CubDB.get(db, {:content_hash, path}),
           CubDB.get(db, {:read_at, path})}
        end

      {:error, _} ->
        fn _path -> {nil, nil, nil} end
    end
  end

  # An unchanged modification time is proof only when it is clearly older
  # than the read that produced the fingerprint. Otherwise the content
  # decides; with no recorded hash the file cannot be shown unchanged.
  defp changed?(path, {stored_mtime, stored_hash, read_at}) do
    case File.stat(path) do
      {:ok, %{mtime: ^stored_mtime}} when not is_nil(stored_mtime) and is_integer(read_at) ->
        if posix(stored_mtime) <= read_at - @racy_margin_s,
          do: false,
          else: content_changed?(path, stored_hash)

      {:ok, _} ->
        content_changed?(path, stored_hash)

      {:error, _} ->
        true
    end
  end

  defp content_changed?(path, stored_hash) do
    case File.read(path) do
      {:ok, content} -> is_nil(stored_hash) or :crypto.hash(:sha256, content) != stored_hash
      {:error, _} -> true
    end
  end

  defp posix(datetime), do: :calendar.datetime_to_gregorian_seconds(datetime) - 62_167_219_200
end
