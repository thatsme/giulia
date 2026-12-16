defmodule Giulia.Monitor.Storage do
  @moduledoc """
  The storage checks and maintenance of the monitor interface (panel K),
  run on the node that holds the index (the worker), one function per
  action, as the matching endpoints do:

  | check | endpoint |
  |---|---|
  | `:cache` | `POST /api/index/verify` (the L2 Merkle tree) |
  | `:l2` | `GET /api/knowledge/verify_l2?check=all` (L1 against L2) |
  | `:l3` | `GET /api/knowledge/verify_l3` (L1 against ArcadeDB) |

  `compact/2` is `POST /api/index/compact` (with `include=arcade` when
  asked).

  The project must be ready (`Giulia.Daemon.Edge.resolve_ready/1`): a
  project being scanned is changing under the check. Failures are
  returned, never raised: `{:error, :missing_path}`, `{:not_ready, info}`,
  `{:error, {:unknown_check, check}}` or `{:error, message}`.
  """

  alias Giulia.Daemon.Edge

  @checks [:cache, :l2, :l3]
  @sample 10

  @doc "The checks `check/2` accepts."
  @spec checks() :: [atom()]
  def checks, do: @checks

  @doc "Run one check on the project; the report as the endpoint answers it."
  @spec check(String.t() | nil, atom()) ::
          {:ok, map()}
          | {:error, :missing_path | {:unknown_check, term()} | String.t()}
          | {:not_ready, Edge.ready_info()}
  def check(raw_path, check) when check in @checks do
    with {:ok, path} <- Edge.resolve_ready(%{"path" => raw_path}) do
      run(check, path)
    end
  end

  def check(_raw_path, check), do: {:error, {:unknown_check, check}}

  defp run(:cache, path), do: Giulia.Persistence.Store.verify_cache(path)

  defp run(:l2, path),
    do: Giulia.Persistence.Verifier.verify_l2(path, sample_per_label: @sample, check: "all")

  defp run(:l3, path) do
    case Giulia.Storage.Arcade.Verifier.verify(path, sample_per_bucket: @sample) do
      {:ok, report} -> {:ok, report}
      {:error, reason} -> {:error, "L3 verification failed: #{inspect(reason)}"}
    end
  end

  @doc """
  Compact the project's L2 cache (CubDB rewrites its file without the
  superseded entries); with `prune_l3?`, also remove ArcadeDB rows of builds
  older than the retention window (`Giulia.Context.ScanConfig`).
  """
  @spec compact(String.t() | nil, boolean()) ::
          {:ok, map()} | {:error, :missing_path | String.t()} | {:not_ready, Edge.ready_info()}
  def compact(raw_path, prune_l3?) do
    with {:ok, path} <- Edge.resolve_ready(%{"path" => raw_path}) do
      case Giulia.Persistence.Store.compact(path) do
        :ok -> {:ok, maybe_prune(%{status: "compacting", path: path}, path, prune_l3?)}
        {:error, reason} -> {:error, "Compaction failed: #{inspect(reason)}"}
      end
    end
  end

  defp maybe_prune(result, _path, false), do: result

  defp maybe_prune(result, path, true) do
    retention = Giulia.Context.ScanConfig.arcade_history_builds()
    pruned = Giulia.Storage.Arcade.Consolidator.prune_old_builds(path, retention)
    Map.put(result, :arcade, %{retention: retention, pruned: pruned})
  end
end
