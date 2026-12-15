defmodule Giulia.Persistence.Writer do
  @moduledoc """
  Async write-behind GenServer for CubDB persistence.

  Accumulates AST writes in a pending map and flushes to CubDB after a
  100ms debounce window. This batches rapid-fire writes from parallel
  indexing into a single `CubDB.put_multi/2` call per project.

  Also provides direct writes for graph, metrics, and embeddings.
  """
  use GenServer

  require Logger

  @debounce_ms 100

  # Client API

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__)
  end

  @typedoc """
  What a file looked like when its AST was parsed: modification time
  (taken before the read), SHA-256 of the bytes parsed, and the posix
  second of the read. Never re-read here: a second read could see a
  newer version than the one parsed.
  """
  @type fingerprint :: %{
          mtime: :calendar.datetime(),
          hash: binary(),
          read_at: integer()
        }

  @doc """
  Queue an AST entry and its fingerprint for batched write-behind. Without
  a fingerprint the stored hash, modification time and read time are
  `nil`, so the file counts as changed until it is indexed again.
  """
  @spec persist_ast(String.t(), String.t(), map(), fingerprint() | nil) :: :ok
  def persist_ast(project_path, file_path, ast_data, fingerprint \\ nil) do
    GenServer.cast(__MODULE__, {:persist_ast, project_path, file_path, ast_data, fingerprint})
  end

  @doc """
  Queue the removal of a deleted file's AST and fingerprint. Ordered with
  the AST writes: a pending write for the file is replaced by the removal.
  """
  @spec delete_ast(String.t(), String.t()) :: :ok
  def delete_ast(project_path, file_path) do
    GenServer.cast(__MODULE__, {:delete_ast, project_path, file_path})
  end

  @doc """
  Delete all cached data for a project. **Synchronous** — returns only
  after CubDB keys for the project have been wiped.

  The previous async-via-Task implementation raced with the immediate
  `persist_ast` casts that `do_scan/1` issues right after `clear_asts/1`:
  if the clear iterator was still running when the freshly-persisted
  entries landed in CubDB, the iterator would delete them too. On
  Plausible cold-rescan this manifested as 30-80 files missing in L2,
  reported by `verify_l2.check=ast` as `file_set_parity = mismatch`.

  Enrichment keys (`{:enrichment, _, _, _}`) are preserved — tool
  ingest cadence is decoupled from source rescan cadence.
  """
  @spec clear_project(String.t()) :: :ok
  def clear_project(project_path) do
    GenServer.call(__MODULE__, {:clear_project, project_path}, 30_000)
  end

  @doc "Persist the serialized knowledge graph."
  @spec persist_graph(String.t(), term()) :: :ok
  def persist_graph(project_path, graph) do
    GenServer.cast(__MODULE__, {:persist_graph, project_path, graph})
  end

  @doc "Persist cached metrics."
  @spec persist_metrics(String.t(), map()) :: :ok
  def persist_metrics(project_path, metrics) do
    GenServer.cast(__MODULE__, {:persist_metrics, project_path, metrics})
  end

  @doc "Persist embedding vectors."
  @spec persist_embeddings(String.t(), atom(), list()) :: :ok
  def persist_embeddings(project_path, type, entries) do
    GenServer.cast(__MODULE__, {:persist_embeddings, project_path, type, entries})
  end

  @doc "Persist project file list."
  @spec persist_project_files(String.t(), [String.t()]) :: :ok
  def persist_project_files(project_path, files) do
    GenServer.cast(__MODULE__, {:persist_project_files, project_path, files})
  end

  @doc "Persist the Merkle tree."
  @spec persist_merkle(String.t(), term()) :: :ok
  def persist_merkle(project_path, tree) do
    GenServer.cast(__MODULE__, {:persist_merkle, project_path, tree})
  end

  @doc """
  Synchronously drain any pending AST writes for `project_path` into
  CubDB before returning. Used by `Indexer.run_post_scan_pipeline/1`
  so verifiers and downstream consumers reading the L2 AST cache
  immediately after `:scan_complete` don't race with the 100ms
  debounce window.

  GenServer.call ordering guarantees this processes after all
  preceding `persist_ast` casts in the writer's mailbox — anything
  queued before the call is durable on return. Cancels the debounce
  timer if no pending entries remain.
  """
  @spec flush_now(String.t()) :: :ok
  def flush_now(project_path) when is_binary(project_path) do
    GenServer.call(__MODULE__, {:flush_now, project_path}, 30_000)
  end

  # Server Callbacks

  @impl true
  @spec init(term()) :: {:ok, map()}
  def init(_) do
    {:ok, %{pending: %{}, timer_ref: nil}}
  end

  @impl true
  @spec handle_cast(term(), map()) :: {:noreply, map()}
  def handle_cast({:persist_ast, project_path, file_path, ast_data, fingerprint}, state) do
    {:noreply, queue(state, project_path, file_path, {:put, ast_data, fingerprint})}
  end

  def handle_cast({:delete_ast, project_path, file_path}, state) do
    {:noreply, queue(state, project_path, file_path, :delete)}
  end

  @impl true
  def handle_cast({:persist_graph, project_path, graph}, state) do
    Task.Supervisor.start_child(Giulia.TaskSupervisor, fn ->
      case Giulia.Persistence.Store.get_db(project_path) do
        {:ok, db} ->
          envelope = %{digest: Giulia.Knowledge.CodeDigest.current(), payload: graph}
          binary = :erlang.term_to_binary(envelope, [:compressed])
          CubDB.put(db, {:graph, :serialized}, binary)

          Logger.debug(
            "Persisted knowledge graph for #{project_path} (#{byte_size(binary)} bytes)"
          )

        {:error, reason} ->
          Logger.warning("Failed to persist graph: #{inspect(reason)}")
      end
    end)

    {:noreply, state}
  end

  @impl true
  def handle_cast({:persist_metrics, project_path, metrics}, state) do
    Task.Supervisor.start_child(Giulia.TaskSupervisor, fn ->
      case Giulia.Persistence.Store.get_db(project_path) do
        {:ok, db} ->
          envelope = %{digest: Giulia.Knowledge.CodeDigest.current(), payload: metrics}
          CubDB.put(db, {:metrics, :cached}, envelope)
          Logger.debug("Persisted metrics cache for #{project_path}")

        {:error, reason} ->
          Logger.warning("Failed to persist metrics: #{inspect(reason)}")
      end
    end)

    {:noreply, state}
  end

  @impl true
  def handle_cast({:persist_embeddings, project_path, type, entries}, state) do
    Task.Supervisor.start_child(Giulia.TaskSupervisor, fn ->
      case Giulia.Persistence.Store.get_db(project_path) do
        {:ok, db} ->
          CubDB.put(db, {:embedding, type}, entries)

          Logger.debug(
            "Persisted #{type} embeddings for #{project_path} (#{length(entries)} entries)"
          )

        {:error, reason} ->
          Logger.warning("Failed to persist embeddings: #{inspect(reason)}")
      end
    end)

    {:noreply, state}
  end

  @impl true
  def handle_cast({:persist_project_files, project_path, files}, state) do
    Task.Supervisor.start_child(Giulia.TaskSupervisor, fn ->
      case Giulia.Persistence.Store.get_db(project_path) do
        {:ok, db} ->
          CubDB.put(db, {:project_files}, files)
          Logger.debug("Persisted project file list for #{project_path} (#{length(files)} files)")

        {:error, reason} ->
          Logger.warning("Failed to persist project files: #{inspect(reason)}")
      end
    end)

    {:noreply, state}
  end

  @impl true
  def handle_cast({:persist_merkle, project_path, tree}, state) do
    Task.Supervisor.start_child(Giulia.TaskSupervisor, fn ->
      case Giulia.Persistence.Store.get_db(project_path) do
        {:ok, db} ->
          CubDB.put(db, {:merkle, :tree}, tree)
          Logger.debug("Persisted Merkle tree for #{project_path}")

        {:error, reason} ->
          Logger.warning("Failed to persist Merkle tree: #{inspect(reason)}")
      end
    end)

    {:noreply, state}
  end

  @impl true
  @spec handle_call(term(), GenServer.from(), map()) :: {:reply, :ok, map()}
  def handle_call({:clear_project, project_path}, _from, state) do
    # Remove pending writes for this project so a debounce that fires
    # right after the clear can't restore stale entries.
    pending = Map.delete(state.pending, project_path)
    clear_db(project_path)
    {:reply, :ok, %{state | pending: pending}}
  end

  def handle_call({:flush_now, project_path}, _from, state) do
    case Map.pop(state.pending, project_path) do
      {nil, _pending} ->
        {:reply, :ok, state}

      {file_map, remaining} ->
        flush_pending(%{project_path => file_map})

        state =
          if map_size(remaining) == 0 do
            cancel_timer(%{state | pending: remaining})
          else
            %{state | pending: remaining}
          end

        {:reply, :ok, state}
    end
  end

  @impl true
  @spec handle_info(term(), map()) :: {:noreply, map()}
  def handle_info(:flush, state) do
    flush_pending(state.pending)
    {:noreply, %{state | pending: %{}, timer_ref: nil}}
  end

  # Private

  defp cancel_timer(%{timer_ref: nil} = state), do: state

  defp cancel_timer(%{timer_ref: ref} = state) do
    Process.cancel_timer(ref)
    %{state | timer_ref: nil}
  end

  # Clear CubDB synchronously — preserve enrichment keys. Tool ingest
  # cadence is decoupled from source rescan cadence; wiping enrichment
  # findings on every scan would break the "ingest persists across
  # rescans" mental model.
  defp clear_db(project_path) do
    case Giulia.Persistence.Store.get_db(project_path) do
      {:ok, db} ->
        keys =
          db
          |> CubDB.select()
          |> Enum.map(fn {key, _val} -> key end)
          |> Enum.reject(&enrichment_key?/1)

        # One transaction. Deleting key by key made one synced commit per
        # key; with the DB on a bind-mounted project dir (.giulia/cache)
        # ~1100 keys took ~87s and timed out the 30s clear_project call.
        :ok = CubDB.delete_multi(db, keys)
        Logger.info("Cleared CubDB cache for #{project_path}")

      {:error, reason} ->
        Logger.warning("Failed to clear CubDB for #{project_path}: #{inspect(reason)}")
    end
  catch
    # Same containment as flush_project/2: a CubDB stopping under us must
    # not take the Writer (and other projects' pending writes) with it.
    :exit, reason ->
      Logger.warning(
        "Clear of CubDB for #{project_path} aborted: " <>
          inspect(reason, limit: 10, printable_limit: 200)
      )
  end

  defp flush_pending(pending) when map_size(pending) == 0, do: :ok

  defp flush_pending(pending) do
    Enum.each(pending, fn {project_path, file_map} -> flush_project(project_path, file_map) end)
  end

  # Flushes run inside the Writer process. A CubDB that stops while we
  # call it (Store.close/1, a reopen) exits the caller; uncaught, that
  # killed the Writer and dropped every other project's pending writes.
  # Contain the exit to the project it belongs to.
  defp flush_project(project_path, file_map) do
    case Giulia.Persistence.Store.get_db(project_path) do
      {:ok, db} ->
        {puts, deletes} = Enum.split_with(file_map, fn {_file, op} -> op != :delete end)

        # AST, hash, modification time and read time of a file are written
        # together, in the same transaction as the removals.
        entries =
          Enum.flat_map(puts, fn {file_path, {:put, ast_data, fingerprint}} ->
            fingerprint = fingerprint || %{}

            [
              {{:ast, file_path}, ast_data},
              {{:content_hash, file_path}, Map.get(fingerprint, :hash)},
              {{:mtime, file_path}, Map.get(fingerprint, :mtime)},
              {{:read_at, file_path}, Map.get(fingerprint, :read_at)}
            ]
          end)

        deleted_keys =
          Enum.flat_map(deletes, fn {file_path, :delete} ->
            [
              {:ast, file_path},
              {:content_hash, file_path},
              {:mtime, file_path},
              {:read_at, file_path}
            ]
          end)

        # Add metadata
        schema_version = Giulia.Persistence.Store.schema_version()
        build = Giulia.Persistence.Store.current_build()

        entries =
          entries ++
            [
              {{:meta, :schema_version}, schema_version},
              {{:meta, :build}, build},
              {{:meta, :last_scan}, DateTime.utc_now()}
            ]

        CubDB.put_and_delete_multi(db, Map.new(entries), deleted_keys)

        # Update Merkle tree with new leaves
        update_merkle_tree(db, file_map)

        file_count = map_size(file_map)
        Logger.info("Flushed #{file_count} AST entries to CubDB for #{project_path}")

      {:error, reason} ->
        Logger.warning("Failed to flush to CubDB for #{project_path}: #{inspect(reason)}")
    end
  catch
    :exit, reason ->
      Logger.warning(
        "Flush to CubDB for #{project_path} aborted (#{map_size(file_map)} files): " <>
          inspect(reason, limit: 10, printable_limit: 200)
      )
  end

  defp update_merkle_tree(db, file_map) do
    # Load existing tree or build fresh
    existing_tree = CubDB.get(db, {:merkle, :tree})

    tree =
      if existing_tree do
        # Update each changed leaf
        Enum.reduce(file_map, existing_tree, fn
          {file_path, :delete}, tree ->
            Giulia.Persistence.Merkle.remove_leaf(tree, file_path)

          {file_path, {:put, ast_data, _fingerprint}}, tree ->
            Giulia.Persistence.Merkle.update_leaf(tree, file_path, ast_data)
        end)
      else
        # Build fresh from all cached ASTs
        all_asts =
          Enum.map(CubDB.select(db, min_key: {:ast, ""}, max_key: {:ast, <<255>>}), fn {{:ast,
                                                                                         path},
                                                                                        data} ->
            {path, data}
          end)

        Giulia.Persistence.Merkle.build(all_asts)
      end

    # Written once, synchronously. It used to be written a second time by
    # an async persist_merkle task, which could land after the next flush
    # and overwrite a newer tree with this one.
    CubDB.put(db, {:merkle, :tree}, tree)
  rescue
    e ->
      Logger.warning("Merkle tree update failed: #{Exception.message(e)}")
  end

  # The last operation queued for a file wins; the debounce restarts.
  defp queue(state, project_path, file_path, operation) do
    project_pending =
      state.pending
      |> Map.get(project_path, %{})
      |> Map.put(file_path, operation)

    state = cancel_timer(state)
    timer_ref = Process.send_after(self(), :flush, @debounce_ms)

    %{
      state
      | pending: Map.put(state.pending, project_path, project_pending),
        timer_ref: timer_ref
    }
  end

  # Enrichment keys live under {:enrichment, tool, project, target}. They
  # belong to a separate ingest lifecycle (CI tools push findings on a
  # different cadence than full source rescans) and must survive
  # clear_project so re-ingestion isn't required after every scan.
  defp enrichment_key?({:enrichment, _tool, _project, _target}), do: true
  defp enrichment_key?(_), do: false
end
