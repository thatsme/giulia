defmodule Giulia.Core.ProjectContext do
  @moduledoc """
  Per-project process, started by `Giulia.Core.ContextManager` for a
  project with a `GIULIA.md`: it holds the parsed constitution (read by the
  architect brief) and the time it started (listed by `GET /api/projects`),
  and starts the project's first scan when it is not indexed yet.
  Multiple ProjectContexts run side by side, one per project.
  """
  use GenServer

  require Logger

  alias Giulia.Context.Indexer
  alias Giulia.Core.ProjectContext.Constitution

  @enforce_keys [:path]
  defstruct [:path, :constitution, started_at: nil]

  # ============================================================================
  # Client API
  # ============================================================================

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    path = Keyword.fetch!(opts, :path)
    GenServer.start_link(__MODULE__, opts, name: via_tuple(path))
  end

  @doc """
  Get the registry name for a project path.
  """
  @spec via_tuple(String.t()) :: {:via, module(), term()}
  def via_tuple(path) do
    {:via, Registry, {Giulia.Registry, {:project, normalize_path(path)}}}
  end

  @doc """
  Get the current constitution for this project.
  """
  @spec get_constitution(GenServer.server()) :: map() | nil
  def get_constitution(pid) do
    GenServer.call(pid, :get_constitution)
  end

  @doc """
  Get the wall-clock time at which this ProjectContext started.

  Used by ContextManager during restart-time rebuild from the Registry,
  so the rebuilt ETS row reflects the project's actual start time
  rather than "approximately now".
  """
  @spec started_at(GenServer.server()) :: DateTime.t() | nil
  def started_at(pid) do
    GenServer.call(pid, :started_at)
  end

  # ============================================================================
  # Server Callbacks
  # ============================================================================

  @impl true
  def init(opts) do
    path = normalize_path(Keyword.fetch!(opts, :path))

    Logger.info("Initializing ProjectContext for #{path}")

    state = %__MODULE__{
      path: path,
      constitution: Constitution.load(Path.join(path, "GIULIA.md")),
      started_at: DateTime.utc_now()
    }

    send(self(), :start_indexing)

    {:ok, state}
  end

  @impl true
  def handle_call(:get_constitution, _from, state) do
    {:reply, state.constitution, state}
  end

  @impl true
  def handle_call(:started_at, _from, state) do
    {:reply, state.started_at, state}
  end

  @impl true
  def handle_info(:start_indexing, state) do
    # A context is started on the first request that needs one (the
    # architect brief's constitution, /api/ping, ...). A project already
    # indexed and ready is not rescanned: that rescan recompiled the project
    # and rebuilt its graph, and held it in 409 for the duration. A project
    # not indexed, empty or failed is scanned as before.
    case Indexer.status(state.path) do
      %{status: :idle, file_count: n} when n > 0 ->
        Logger.info("Project #{state.path} already indexed — no scan on context start")

      _ ->
        Logger.info("Starting AST indexing for #{state.path}")

        Task.Supervisor.start_child(Giulia.TaskSupervisor, fn ->
          Indexer.index_path(state.path)
        end)
    end

    {:noreply, state}
  end

  # Defining handle_info/2 replaces the default `use GenServer` injects:
  # without this clause an unexpected message would crash the server.
  def handle_info(message, state) do
    Logger.warning("[ProjectContext] ignored unexpected message: #{inspect(message, limit: 10)}")
    {:noreply, state}
  end

  # ============================================================================
  # Private - Utilities
  # ============================================================================

  defp normalize_path(path) do
    # Don't use Path.expand - it breaks Windows paths on Linux
    # The path should already be translated by PathMapper
    path
    |> String.replace("\\", "/")
    |> String.trim_trailing("/")
  end
end
