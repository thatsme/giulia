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

  A check walks the source folders and stats every file (about a quarter
  of a second for 400 files on a host-mounted folder), so its result is
  cached per project for `@ttl_ms` and dropped when a scan of the project
  completes (`invalidate/1`). A project that is not indexed, or is being
  scanned, has no report.
  """

  use GenServer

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
  The freshness report of an indexed project, from the cache when it is
  younger than #{div(@ttl_ms, 1000)} s; `nil` when the project is not
  indexed or a scan of it is running.
  """
  @spec report(String.t() | nil) :: report() | nil
  def report(project_path) when is_binary(project_path) and project_path != "" do
    case Giulia.Context.Indexer.status(project_path) do
      %{status: :idle, file_count: n} = status when n > 0 ->
        Map.put(cached_report(project_path), :refreshing, Map.get(status, :refreshing) != nil)

      _ ->
        nil
    end
  end

  def report(_project_path), do: nil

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
  def check(project_path, indexed, stored) do
    %{changed: changed, added: added, deleted: deleted} =
      changes(project_path, indexed, stored)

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
    {:ok, nil}
  end

  # A report describes one index generation (Giulia.Context.Generation):
  # it is served only while that generation is current, and a report whose
  # check overlapped a change of the index is returned but not cached.
  defp cached_report(project_path) do
    now = System.monotonic_time(:millisecond)
    generation = Giulia.Context.Generation.current(project_path)

    case :ets.lookup(@table, project_path) do
      [{_, at, report, ^generation}] when now - at < @ttl_ms ->
        report

      _ ->
        report = check(project_path, indexed_paths(project_path), stored_lookup(project_path))

        if Giulia.Context.Generation.stable?(project_path, generation),
          do: :ets.insert(@table, {project_path, now, report, generation})

        report
    end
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
