defmodule OldApp.Application do
  @moduledoc """
  Fixture for Giulia.Knowledge.SupervisionTest: Giulia's application.ex as
  it was before v0.4.0 (modules renamed to OldApp.*), kept for its shapes:
  two Supervisor.start_link call sites under one name, two
  DynamicSupervisors, conditional tiers. Not compiled.

  Original moduledoc: Giulia OTP Application.

  Architecture: Daemon-Client Model

  When started normally (via mix or iex):
  - Core services start (Registry, Tools, Providers)
  - Context services are lazy (started when daemon runs)

  When started as daemon:
  - Full supervision tree including ProjectContexts
  - Persistent across terminal sessions

  Supervision tree:
  - Registry for named process lookup
  - Context.Store (ETS) for codebase state
  - Tools.Registry for auto-discovered tools
  - Context.Indexer for background AST scanning
  - Provider.Supervisor for API/Local connections
  - Agent.Supervisor for task-specific agents

  Daemon-specific (started by OldApp.Daemon.start/0):
  - Core.ProjectSupervisor for per-project contexts
  - Core.ContextManager for routing requests
  """
  use Application

  @impl true
  def start(_type, _args) do
    # Check if running as thin client (escript) - don't start daemon services
    # The client only needs Req HTTP client, no supervision tree
    if client_mode?() do
      # Empty supervision tree - client just makes HTTP calls
      Supervisor.start_link([], strategy: :one_for_one, name: OldApp.Supervisor)
    else
      start_daemon_mode()
    end
  end

  # Detect if we're running as the thin client (escript)
  # Client mode = NOT in container AND NOT explicitly running as daemon
  defp client_mode? do
    explicit_client = System.get_env("GIULIA_CLIENT_MODE") == "true"
    explicit_daemon = System.get_env("GIULIA_DAEMON_MODE") == "true"
    in_container = System.get_env("GIULIA_IN_CONTAINER") == "true"

    cond do
      explicit_client -> true
      explicit_daemon -> false
      # Container = daemon mode
      in_container -> false
      # Default outside container = client mode
      true -> true
    end
  end

  defp start_daemon_mode do
    port =
      case Integer.parse(System.get_env("GIULIA_PORT", "4000")) do
        {n, _} -> n
        :error -> 4000
      end

    role = OldApp.Role.role()

    OldApp.Core.PathMapper.log_configuration()

    base_children = [
      # Registry for named process lookup
      {Registry, keys: :unique, name: OldApp.Registry},

      # Task supervisor for supervised async tasks
      {Task.Supervisor, name: OldApp.TaskSupervisor},

      # Notices across worker and monitor (OldApp.Monitor.Notices). Before
      # Knowledge.Store and Monitor.Store, which publish on it.
      {Phoenix.PubSub, name: OldApp.PubSub},

      # ETS heir for tables whose owners can crash. Must start before
      # Context.Store / Knowledge.Store so they can register it as :heir
      # at creation time. See GIULIA.md "Restart-time state recovery".
      OldApp.EtsKeeper,

      # ETS-backed context store for project state
      OldApp.Context.Store,

      # Persistent key-value store (CubDB lifecycle per project)
      OldApp.Persistence.Store,

      # Async write-behind for CubDB (100ms debounce batching)
      OldApp.Persistence.Writer,

      # Tool registry (auto-discovers tools on boot)
      OldApp.Tools.Registry,

      # Cached comparison of each project's index with its files on disk
      OldApp.Context.Freshness,

      # Background AST indexer
      OldApp.Context.Indexer,

      # Knowledge graph (depends on Store + Indexer)
      OldApp.Knowledge.Store,

      # L1↔L2 warm-restore on boot (must come after Knowledge.Store +
      # Persistence.Store + Context.Store — calls restore_graph/restore_metrics
      # which write into their ETS tables).
      OldApp.Persistence.WarmRestore,

      # Refreshes active projects once their files stop changing
      # (priv/config/live_reindex.json)
      OldApp.Context.LiveReindex
    ]

    # ArcadeDB (L3): snapshot indexer (listens for {:graph_ready} from
    # Knowledge.Store) and periodic consolidator. The cross-build history
    # belongs to the node that analyses projects; the monitor keeps none,
    # so two nodes never write and prune the same project's history.
    l3_children =
      if role == :monitor do
        []
      else
        [OldApp.Storage.Arcade.Indexer, OldApp.Storage.Arcade.Consolidator]
      end

    # Heavy children — skipped in monitor mode to save ~200MB RAM
    # (EmbeddingServing loads a ~90MB transformer model the monitor never uses)
    heavy_children =
      if role == :monitor do
        []
      else
        [
          # Embedding model serving (optional — returns :ignore if model fails to load)
          OldApp.Intelligence.EmbeddingServing,

          # Semantic search index (depends on Store + EmbeddingServing)
          OldApp.Intelligence.SemanticIndex
        ]
      end

    inference_children =
      if role == :monitor do
        []
      else
        [
          # Dynamic supervisor for provider connections
          {DynamicSupervisor, strategy: :one_for_one, name: OldApp.Provider.Supervisor},

          # Trace storage for debugging inference runs
          OldApp.Inference.Trace,

          # Event broadcaster for SSE streaming
          OldApp.Inference.Events,

          # Approval manager for interactive consent gate
          OldApp.Inference.Approval,

          # Inference subsystem (pools with back-pressure)
          OldApp.Inference.Supervisor
        ]
      end

    tail_children = [
      # Logic Monitor event buffer (Build 95)
      OldApp.Monitor.Store,

      # Dynamic supervisor for per-project contexts
      {DynamicSupervisor, strategy: :one_for_one, name: OldApp.Core.ProjectSupervisor},

      # Context manager - routes requests to correct ProjectContext
      OldApp.Core.ContextManager,

      # Runtime collector (periodic BEAM health snapshots)
      OldApp.Runtime.Collector,

      # Ingest store for Monitor→Worker snapshot pipeline (Build 133)
      OldApp.Runtime.IngestStore,

      # Observation controller for async start/stop observation (Build 133)
      OldApp.Runtime.Observer,

      # Auto-connect to target node (returns :ignore if GIULIA_CONNECT_NODE unset)
      {OldApp.Runtime.AutoConnect, []},

      # Monitor lifecycle orchestrator (returns :ignore unless GIULIA_ROLE=monitor)
      {OldApp.Runtime.Monitor, []}
    ]

    # MCP Server (Model Context Protocol) — only starts if GIULIA_MCP_KEY is
    # set to a non-empty value (compose passes an empty one by default)
    mcp_children =
      if System.get_env("GIULIA_MCP_KEY") not in [nil, ""] do
        [{OldApp.MCP.Server, transport: {:streamable_http, start: true}}]
      else
        []
      end

    all_children =
      base_children ++
        l3_children ++
        heavy_children ++ inference_children ++ tail_children ++ mcp_children

    # The monitor serves the daemon API and its interface (/ui) through the
    # Phoenix endpoint; the worker and a standalone daemon serve the API only.
    http_children =
      if role == :monitor do
        [
          {OldApp.MonitorWeb.Endpoint,
           OldApp.MonitorWeb.Endpoint.start_options(http: [port: port], server: true)}
        ]
      else
        [{Bandit, plug: OldApp.Daemon.Endpoint, port: port}]
      end

    # Skip HTTP endpoint in test env (port already in use by the running daemon)
    children =
      if Mix.env() == :test do
        all_children
      else
        all_children ++ http_children
      end

    opts = [strategy: :one_for_one, name: OldApp.Supervisor]
    result = Supervisor.start_link(children, opts)

    # Attach telemetry handlers after supervisor is up (Build 95)
    case result do
      {:ok, _pid} ->
        OldApp.Monitor.Telemetry.attach()
        attach_enrichment_cache_invalidation()

      _ ->
        :ok
    end

    result
  end

  # Drop the stale dead_code cache whenever enrichment findings change. The
  # handler lives on Knowledge.Store; wiring it through the telemetry event
  # Enrichment.Ingest already emits keeps Enrichment free of any compile-time
  # dependency on Knowledge — a direct call there would close a dependency
  # cycle (Knowledge.Store already transitively reaches Enrichment.Ingest).
  defp attach_enrichment_cache_invalidation do
    :telemetry.attach(
      "giulia-enrichment-dead-code-cache-invalidation",
      [:giulia, :enrichment, :ingest],
      &OldApp.Knowledge.Store.handle_enrichment_event/4,
      nil
    )
  end
end
