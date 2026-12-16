defmodule Giulia.Context.ScanLog do
  @moduledoc """
  The recent scans of each project, as `Giulia.Context.Indexer` ran them:
  the newest 20 per project, newest first. The Indexer keeps the log in
  its state; it is not persisted, so it starts empty with the daemon.

  An entry:

    * `kind` — `"scan"` (from the L2 cache where it is current, otherwise
      from the files), `"forced scan"` (from the files), `"refresh"` (the
      changed files of an indexed project) or `"warm restore"` (the index
      restored from L2 when the daemon started);
    * `started_at` — `DateTime`;
    * `duration_ms` — from start to final status; `nil` for a warm restore;
    * `outcome` — `"ok"`, `"empty"` (no file indexed), `"unchanged"` (a
      refresh that found no change) or `"failed"`;
    * `files` — files indexed (a refresh: files re-indexed);
    * `error` — why it failed, else `nil`.
  """

  @max_entries 20

  @type entry :: %{
          kind: String.t(),
          started_at: DateTime.t(),
          duration_ms: non_neg_integer() | nil,
          outcome: String.t(),
          files: non_neg_integer(),
          error: String.t() | nil
        }

  @type t :: %__MODULE__{
          running: %{String.t() => {String.t(), DateTime.t(), integer()}},
          entries: %{String.t() => [entry()]}
        }

  defstruct running: %{}, entries: %{}

  @doc "An empty log."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "A scan of `kind` started for `project`; a running one is replaced."
  @spec start(t(), String.t(), String.t()) :: t()
  def start(%__MODULE__{} = log, project, kind) do
    started = {kind, DateTime.utc_now(), System.monotonic_time(:millisecond)}
    %{log | running: Map.put(log.running, project, started)}
  end

  @doc """
  The running scan of `project` ended with `outcome`; without one running,
  the log is unchanged.
  """
  @spec finish(t(), String.t(), String.t(), non_neg_integer(), String.t() | nil) :: t()
  def finish(%__MODULE__{} = log, project, outcome, files, error \\ nil) do
    case Map.pop(log.running, project) do
      {nil, _running} ->
        log

      {{kind, started_at, started_ms}, running} ->
        duration = System.monotonic_time(:millisecond) - started_ms
        entry = entry(kind, started_at, duration, outcome, files, error)
        add(%{log | running: running}, project, entry)
    end
  end

  @doc "A warm restore of `project` with `files` files."
  @spec restored(t(), String.t(), non_neg_integer()) :: t()
  def restored(%__MODULE__{} = log, project, files),
    do: add(log, project, entry("warm restore", DateTime.utc_now(), nil, "ok", files, nil))

  @doc "The entries of `project`, newest first."
  @spec entries(t(), String.t()) :: [entry()]
  def entries(%__MODULE__{} = log, project), do: Map.get(log.entries, project, [])

  defp entry(kind, started_at, duration, outcome, files, error) do
    %{
      kind: kind,
      started_at: started_at,
      duration_ms: duration,
      outcome: outcome,
      files: files,
      error: error
    }
  end

  defp add(log, project, entry) do
    entries = Map.update(log.entries, project, [entry], &Enum.take([entry | &1], @max_entries))
    %{log | entries: entries}
  end
end
