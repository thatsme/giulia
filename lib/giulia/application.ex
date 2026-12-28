defmodule Giulia.Application do
  @moduledoc """
  Giulia OTP application: the daemon's supervision tree.

  The children depend on the node's role (`Giulia.Role`): the worker and a
  standalone daemon run the index, the knowledge graph, the L2 and L3
  stores, embeddings and the HTTP API; the monitor skips L3 and the
  embedding model, and serves the API and the monitor interface through
  the Phoenix endpoint. The MCP server starts only when `GIULIA_MCP_KEY`
  is set.
  """
  use Application

  @impl true
  def start(_type, _args) do
    port =
      case Integer.parse(System.get_env("GIULIA_PORT", "4000")) do
        {n, _} -> n
        :error -> 4000
      end

    role = Giulia.Role.role()

    Giulia.Core.PathMapper.log_configuration()

    base_children = [
      # Registry for named process lookup
      {Registry, keys: :unique, name: Giulia.Registry},

      # Task supervisor for supervised async tasks
      {Task.Supervisor, name: Giulia.TaskSupervisor},

      # Notices across worker and monitor (Giulia.Monitor.Notices). Before
      # Knowledge.Store and Monitor.Store, which publish on it.
      {Phoenix.PubSub, name: Giulia.PubSub},

      # ETS heir for tables whose owners can crash. Must start before
      # Context.Store / Knowledge.Store so they can register it as :heir
      # at creation time. See GIULIA.md "Restart-time state recovery".
      Giulia.EtsKeeper,

      # ETS-backed context store for project state
      Giulia.Context.Store,

      # Persistent key-value store (CubDB lifecycle per project)
      Giulia.Persistence.Store,

      # Async write-behind for CubDB (100ms debounce batching)
      Giulia.Persistence.Writer,

      # Cached comparison of each project's index with its files on disk
      Giulia.Context.Freshness,

      # Background AST indexer
      Giulia.Context.Indexer,

      # Knowledge graph (depends on Store + Indexer)
      Giulia.Knowledge.Store,

      # L1↔L2 warm-restore on boot (must come after Knowledge.Store +
      # Persistence.Store + Context.Store — calls restore_graph/restore_metrics
      # which write into their ETS tables).
      Giulia.Persistence.WarmRestore,

      # Refreshes active projects once their files stop changing
      # (priv/config/live_reindex.json)
      Giulia.Context.LiveReindex
    ]

    # ArcadeDB (L3): snapshot indexer (listens for {:graph_ready} from
    # Knowledge.Store) and periodic consolidator. The cross-build history
    # belongs to the node that analyses projects; the monitor keeps none,
    # so two nodes never write and prune the same project's history.
    l3_children =
      if role == :monitor do
        []
      else
        [Giulia.Storage.Arcade.Indexer, Giulia.Storage.Arcade.Consolidator]
      end

    # Heavy children — skipped in monitor mode to save ~200MB RAM
    # (EmbeddingServing loads a ~90MB transformer model the monitor never uses)
    heavy_children =
      if role == :monitor do
        []
      else
        [
          # Embedding model serving (optional — returns :ignore if model fails to load)
          Giulia.Intelligence.EmbeddingServing,

          # Semantic search index (depends on Store + EmbeddingServing)
          Giulia.Intelligence.SemanticIndex
        ]
      end

    tail_children = [
      # Logic Monitor event buffer (Build 95)
      Giulia.Monitor.Store,

      # Dynamic supervisor for per-project contexts
      {DynamicSupervisor, strategy: :one_for_one, name: Giulia.Core.ProjectSupervisor},

      # Context manager - routes requests to correct ProjectContext
      Giulia.Core.ContextManager,

      # Runtime collector (periodic BEAM health snapshots)
      Giulia.Runtime.Collector,

      # Ingest store for Monitor→Worker snapshot pipeline (Build 133)
      Giulia.Runtime.IngestStore,

      # Observation controller for async start/stop observation (Build 133)
      Giulia.Runtime.Observer,

      # Auto-connect to target node (returns :ignore if GIULIA_CONNECT_NODE unset)
      {Giulia.Runtime.AutoConnect, []},

      # Monitor lifecycle orchestrator (returns :ignore unless GIULIA_ROLE=monitor)
      {Giulia.Runtime.Monitor, []}
    ]

    # Projects cloned from GitHub (GIULIA_MANAGED_PROJECTS, off by default;
    # never on the monitor)
    source_children =
      if Giulia.Projects.Sources.enabled?(), do: [Giulia.Projects.Sources], else: []

    # Vulnerability advisories of Hex packages, downloaded (never on the monitor)
    advisory_children =
      if Giulia.Advisories.Database.enabled?(), do: [Giulia.Advisories.Database], else: []

    # MCP Server (Model Context Protocol) — only starts if GIULIA_MCP_KEY is
    # set to a non-empty value (compose passes an empty one by default)
    mcp_children =
      if System.get_env("GIULIA_MCP_KEY") not in [nil, ""] do
        [{Giulia.MCP.Server, transport: {:streamable_http, start: true}}]
      else
        []
      end

    all_children =
      base_children ++
        l3_children ++
        heavy_children ++ tail_children ++ source_children ++ advisory_children ++ mcp_children

    # The monitor serves the daemon API and its interface (/ui) through the
    # Phoenix endpoint; the worker and a standalone daemon serve the API only.
    http_children =
      if role == :monitor do
        [
          {Giulia.MonitorWeb.Endpoint,
           Giulia.MonitorWeb.Endpoint.start_options(http: [port: port], server: true)}
        ]
      else
        [{Bandit, plug: Giulia.Daemon.Endpoint, port: port}]
      end

    # Skip HTTP endpoint in test env (port already in use by the running daemon)
    children =
      if Mix.env() == :test do
        all_children
      else
        all_children ++ http_children
      end

    opts = [strategy: :one_for_one, name: Giulia.Supervisor]
    result = Supervisor.start_link(children, opts)

    # Attach telemetry handlers after supervisor is up (Build 95)
    case result do
      {:ok, _pid} ->
        Giulia.Monitor.Telemetry.attach()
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
      &Giulia.Knowledge.Store.handle_enrichment_event/4,
      nil
    )
  end
end
