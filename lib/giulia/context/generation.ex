defmodule Giulia.Context.Generation do
  @moduledoc """
  The index generation of each project: a counter that is odd while the
  project's index (ASTs, file list, graph) is being changed and even once
  the change is complete. It is the sequence number of a seqlock: a reader
  that records the generation before reading and finds it unchanged and
  even afterwards has read one consistent index; otherwise it reads again
  (`Giulia.Daemon.Consistency`).

  `Giulia.Context.Indexer` is the only writer: it counts the changes open
  on a project (a scan from its start to its final status, a single-file
  update) and advances the generation when the first opens and when the
  last closes. The counter lives in the `Giulia.Context.Store` ETS table,
  which `Giulia.EtsKeeper` keeps across a restart of its owner.
  """

  @table Giulia.Context.Store

  @doc "The current generation of `project_path`; 0 for a project never changed."
  @spec current(String.t()) :: non_neg_integer()
  def current(project_path) do
    case :ets.lookup(@table, key(project_path)) do
      [{_, generation}] -> generation
      [] -> 0
    end
  end

  @doc """
  True when the index of `project_path` is at `generation` and not being
  changed: nothing has changed it since `generation` was read.
  """
  @spec stable?(String.t(), non_neg_integer()) :: boolean()
  def stable?(project_path, generation),
    do: rem(generation, 2) == 0 and current(project_path) == generation

  @doc false
  # Called by the Indexer only: once when the first change on the project
  # opens (even -> odd) and once when the last one closes (odd -> even).
  @spec advance(String.t()) :: non_neg_integer()
  def advance(project_path),
    do: :ets.update_counter(@table, key(project_path), 1, {key(project_path), 0})

  @doc false
  # The Indexer starts with no change open: a generation left odd by a
  # crashed Indexer is closed so readers are not held off for good.
  @spec close_all_open() :: :ok
  def close_all_open do
    @table
    |> :ets.match_object({{:index_generation, :_}, :_})
    |> Enum.each(fn {{:index_generation, project_path}, generation} ->
      if rem(generation, 2) == 1, do: advance(project_path)
    end)
  end

  defp key(project_path), do: {:index_generation, project_path}
end
