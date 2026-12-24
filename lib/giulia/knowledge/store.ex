defmodule Giulia.Knowledge.Store do
  @moduledoc """
  Knowledge Graph — Project Topology as a Directed Graph.

  Write coordinator + read facade. All graph data lives in ETS
  (`:giulia_knowledge_graphs`) with `read_concurrency: true` for
  concurrent reads. The GenServer exists only to serialize writes
  (rebuild, restore, semantic edge insertion).

  Read queries are delegated to `Store.Reader` which accesses ETS directly,
  bypassing the GenServer mailbox entirely.

  Vertex types (via labels):
  - :module    — e.g. "Giulia.Context.SearchCode"
  - :function  — e.g. "Giulia.Context.SearchCode.execute/2"
  - :struct    — e.g. "Giulia.Context.SearchCode" (same name, different label)
  - :behaviour — e.g. "Giulia.Enrichment.Source" (defines @callback)

  Edge types (via labels):
  - :depends_on  — Module A imports/aliases/uses Module B
  - :calls       — Function A calls Function B (from xref)
  - :implements  — Module implements a behaviour (@behaviour)
  - :references  — Module references a struct from another module
  """
  use GenServer

  require Logger

  alias Giulia.Knowledge.Analyzer
  alias Giulia.Knowledge.Builder
  alias Giulia.Knowledge.Store.Reader

  @table :giulia_knowledge_graphs

  @type project_path :: String.t()
  @type vertex_id :: String.t()
  @type impact_map :: %{
          vertex: vertex_id(),
          upstream: [{vertex_id(), non_neg_integer()}],
          downstream: [{vertex_id(), non_neg_integer()}],
          function_edges: [{String.t(), [vertex_id()]}],
          depth: non_neg_integer()
        }
  @type graph_stats :: %{
          vertices: non_neg_integer(),
          edges: non_neg_integer(),
          components: non_neg_integer(),
          type_counts: map(),
          hubs: [{vertex_id(), non_neg_integer()}]
        }
  @type centrality_info :: %{
          in_degree: non_neg_integer(),
          out_degree: non_neg_integer(),
          dependents: [vertex_id()]
        }

  # ============================================================================
  # Client API — Writes (GenServer)
  # ============================================================================

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts) do
    GenServer.start_link(__MODULE__, [], name: __MODULE__)
  end

  @doc """
  Rebuild the entire knowledge graph from Context.Store AST data.

  Builds in the caller's process, so this GenServer stays free for reads,
  and returns once the graph is published (ETS, persistence, ArcadeDB
  notice). Heavy metrics are then warmed in the background. The Indexer
  reports a project ready only after this returns, so ready means the
  graph exists. A build that raises propagates to the caller.
  """
  @spec rebuild(project_path()) :: :ok
  def rebuild(project_path) when is_binary(project_path) do
    publish(project_path, Builder.build_graph(Giulia.Context.Store.all_asts(project_path)))
  end

  @doc """
  Publish a graph built elsewhere for `project_path` (ETS, persistence,
  ArcadeDB notice, metric warm-up), synchronously. A refresh builds its
  graph from the staged files before writing any of them, then publishes it.
  """
  @spec publish(project_path(), Graph.t()) :: :ok
  def publish(project_path, graph) when is_binary(project_path) do
    GenServer.call(__MODULE__, {:publish_graph, project_path, graph}, 30_000)
  end

  @doc "Rebuild with a specific set of AST data (sync, for testing/commit verification)."
  @spec rebuild(project_path(), %{String.t() => map()}) :: :ok
  def rebuild(project_path, ast_data) when is_binary(project_path) and is_map(ast_data) do
    GenServer.call(__MODULE__, {:rebuild, project_path, ast_data}, 30_000)
  end

  @doc "Add a semantic edge to the knowledge graph."
  @spec add_semantic_edge(project_path(), vertex_id(), vertex_id(), String.t()) :: :ok
  def add_semantic_edge(project_path, from, to, reason) do
    GenServer.call(__MODULE__, {:add_semantic_edge, project_path, from, to, reason})
  end

  @doc """
  Restore a previously persisted knowledge graph (called by Loader
  during warm start). Synchronous so callers can rely on the graph
  being visible in ETS (and thus in `list_projects/0`) once it
  returns — the warm-restore path depends on this ordering.
  """
  @spec restore_graph(project_path(), term()) :: :ok
  def restore_graph(project_path, graph) do
    GenServer.call(__MODULE__, {:restore_graph, project_path, graph})
  end

  @doc """
  Recompute the metric caches of every project from its current graph,
  after an edit of a configuration they depend on (`scoring.json`,
  `dispatch_patterns.json`). The caches are emptied at once, so a reader
  meanwhile computes what it needs from the new values; each project's
  warm-up then runs in the background as after a rebuild, and its
  graph-ready notice is sent when it completes.
  """
  @spec recompute_metrics() :: :ok
  def recompute_metrics, do: GenServer.call(__MODULE__, :recompute_metrics)

  @doc """
  Restore previously persisted metric caches. Synchronous for the
  same reason as `restore_graph/2` — downstream code may read the
  metrics immediately after restore returns.
  """
  @spec restore_metrics(project_path(), map()) :: :ok
  def restore_metrics(project_path, metrics) do
    GenServer.call(__MODULE__, {:restore_metrics, project_path, metrics})
  end

  # ============================================================================
  # Client API — Reads (delegated to Reader, bypass GenServer)
  # ============================================================================

  @spec stats(project_path()) :: graph_stats()
  defdelegate stats(project_path), to: Reader

  @spec centrality(project_path(), vertex_id()) ::
          {:ok, centrality_info()} | {:error, {:not_found, vertex_id()}}
  defdelegate centrality(project_path, module), to: Reader

  @spec dependents(project_path(), vertex_id()) ::
          {:ok, [vertex_id()]} | {:error, {:not_found, vertex_id()}}
  defdelegate dependents(project_path, module), to: Reader

  @spec dependencies(project_path(), vertex_id()) ::
          {:ok, [vertex_id()]} | {:error, {:not_found, vertex_id()}}
  defdelegate dependencies(project_path, module), to: Reader

  @spec trace_path(project_path(), vertex_id(), vertex_id()) ::
          {:ok, :no_path | [vertex_id()]} | {:error, {:not_found, vertex_id()}}
  defdelegate trace_path(project_path, from, to), to: Reader

  @spec find_cycles(project_path()) :: {:ok, map()}
  defdelegate find_cycles(project_path), to: Reader

  @spec find_fan_in_out(project_path()) :: {:ok, map()}
  defdelegate find_fan_in_out(project_path), to: Reader

  @spec find_dead_code(project_path()) :: {:ok, map()}
  defdelegate find_dead_code(project_path), to: Reader

  @spec find_dead_code(project_path(), keyword()) :: {:ok, map()}
  defdelegate find_dead_code(project_path, opts), to: Reader

  @spec find_god_modules(project_path()) :: {:ok, map()}
  defdelegate find_god_modules(project_path), to: Reader

  @spec find_god_modules(project_path(), keyword()) :: {:ok, map()}
  defdelegate find_god_modules(project_path, opts), to: Reader

  @spec find_orphan_specs(project_path()) :: {:ok, map()}
  defdelegate find_orphan_specs(project_path), to: Reader

  @spec find_coupling(project_path()) :: {:ok, map()}
  defdelegate find_coupling(project_path), to: Reader

  @spec find_api_surface(project_path()) :: {:ok, map()}
  defdelegate find_api_surface(project_path), to: Reader

  @spec heatmap(project_path()) :: {:ok, map()}
  defdelegate heatmap(project_path), to: Reader

  @spec heatmap(project_path(), keyword()) ::
          {:ok, map()} | {:error, {:unknown_risk_type, String.t()}}
  defdelegate heatmap(project_path, opts), to: Reader

  @spec change_risk_score(project_path()) :: {:ok, map()}
  defdelegate change_risk_score(project_path), to: Reader

  @spec check_behaviour_integrity(project_path(), vertex_id()) ::
          {:ok, :consistent} | {:error, :not_found | [map()]}
  defdelegate check_behaviour_integrity(project_path, behaviour), to: Reader

  @spec check_all_behaviours(project_path()) :: {:ok, :consistent} | {:error, map()}
  defdelegate check_all_behaviours(project_path), to: Reader

  @spec behaviour_coverage(project_path()) :: %{
          behaviours_checked: non_neg_integer(),
          implementers_checked: non_neg_integer()
        }
  defdelegate behaviour_coverage(project_path), to: Reader

  @spec all_modules(project_path()) :: {:ok, [map()]}
  defdelegate all_modules(project_path), to: Reader

  @spec all_functions(project_path()) :: {:ok, [map()]}
  defdelegate all_functions(project_path), to: Reader

  @spec all_dependencies(project_path()) :: {:ok, [{vertex_id(), vertex_id(), atom()}]}
  defdelegate all_dependencies(project_path), to: Reader

  @spec all_dependencies_with_rollup(project_path()) ::
          {:ok, [{vertex_id(), vertex_id(), atom()}]}
  defdelegate all_dependencies_with_rollup(project_path), to: Reader

  @spec all_function_call_edges(project_path()) :: {:ok, [{vertex_id(), vertex_id(), atom()}]}
  defdelegate all_function_call_edges(project_path), to: Reader

  @spec all_function_call_edges_with_via(project_path()) ::
          {:ok, [{vertex_id(), vertex_id(), atom(), atom()}]}
  defdelegate all_function_call_edges_with_via(project_path), to: Reader

  @spec graph(project_path()) :: Graph.t()
  defdelegate graph(project_path), to: Reader

  @spec get_implementers(project_path(), vertex_id()) :: {:ok, [vertex_id()]}
  defdelegate get_implementers(project_path, behaviour), to: Reader

  @spec pre_impact_check(project_path(), map()) :: {:ok, map()}
  defdelegate pre_impact_check(project_path, params), to: Reader

  @spec supervision(project_path()) :: map()
  defdelegate supervision(project_path), to: Reader

  @spec otp_risks(project_path(), keyword()) :: {:ok, map()}
  defdelegate otp_risks(project_path, opts), to: Reader

  # Default-arg wrappers (defdelegate can't express defaults)
  @spec impact_map(project_path(), vertex_id(), non_neg_integer()) ::
          {:ok, impact_map()} | {:error, {:not_found, vertex_id(), [vertex_id()], map()}}
  def impact_map(project_path, vertex_id, depth \\ 2) do
    Reader.impact_map(project_path, vertex_id, depth)
  end

  @spec style_oracle(project_path(), String.t(), non_neg_integer()) ::
          {:ok, map()} | {:error, term()}
  def style_oracle(project_path, query, top_k \\ 3) do
    Reader.style_oracle(project_path, query, top_k)
  end

  @spec find_unprotected_hubs(project_path(), keyword()) ::
          {:ok, %{modules: [map()], count: non_neg_integer(), severity_counts: map()}}
  def find_unprotected_hubs(project_path, opts \\ []) do
    Reader.find_unprotected_hubs(project_path, opts)
  end

  @spec struct_lifecycle(project_path(), String.t() | nil) ::
          {:ok, %{structs: [map()], count: non_neg_integer()}}
  def struct_lifecycle(project_path, struct_module \\ nil) do
    Reader.struct_lifecycle(project_path, struct_module)
  end

  @spec logic_flow(project_path(), String.t(), String.t()) ::
          {:ok, [map()]} | {:ok, :no_path} | {:error, {:not_found, String.t()}}
  def logic_flow(project_path, from_mfa, to_mfa) do
    Reader.logic_flow(project_path, from_mfa, to_mfa)
  end

  @spec find_conventions(project_path()) :: {:ok, map()}
  defdelegate find_conventions(project_path), to: Reader

  @spec find_conventions(project_path(), String.t() | keyword()) :: {:ok, map()}
  defdelegate find_conventions(project_path, module_filter_or_opts), to: Reader

  # ============================================================================
  # Composite read operations — single source of truth.
  #
  # The protocol surfaces (`Giulia.Daemon.Routers.*` and
  # `Giulia.MCP.Dispatch.*`) MUST reduce to a single call into one of
  # these functions for the corresponding tool/endpoint. Multi-step
  # orchestration must not live in the protocol layer; otherwise the
  # same logical operation drifts between HTTP and MCP surfaces.
  # ============================================================================

  @doc """
  Composite project audit: unprotected hubs + struct lifecycle + semantic
  duplicates + behaviour integrity in one payload. Each subsystem returns
  a documented empty-shape on its own error so the audit response is
  always well-formed.
  """
  @spec audit(project_path()) ::
          {:ok,
           %{
             audit_version: String.t(),
             unprotected_hubs: map(),
             struct_lifecycle: map(),
             semantic_duplicates: map(),
             behaviour_integrity: map()
           }}
  def audit(project_path) do
    unprotected_hubs =
      case find_unprotected_hubs(project_path) do
        {:ok, result} -> result
        {:error, _} -> %{modules: [], count: 0, severity_counts: %{red: 0, yellow: 0}}
      end

    struct_lifecycle =
      case struct_lifecycle(project_path) do
        {:ok, result} -> result
        {:error, _} -> %{structs: [], count: 0}
      end

    semantic_duplicates =
      case Giulia.Intelligence.SemanticIndex.find_duplicates(project_path) do
        {:ok, result} -> result
        {:error, _} -> %{clusters: [], count: 0, note: "Semantic search unavailable"}
      end

    behaviour_integrity =
      case check_all_behaviours(project_path) do
        {:ok, :consistent} ->
          %{status: "consistent", fractures: []}

        {:error, fractures} when is_map(fractures) ->
          %{status: "fractured", fractures: format_fracture_map(fractures)}

        _ ->
          %{status: "unknown", fractures: []}
      end

    {:ok,
     %{
       audit_version: "build_90",
       unprotected_hubs: unprotected_hubs,
       struct_lifecycle: struct_lifecycle,
       semantic_duplicates: semantic_duplicates,
       behaviour_integrity: behaviour_integrity
     }}
  end

  @doc """
  Behaviour integrity report — `check_all_behaviours/1` plus consistent
  serialization shape for the `consistent` and `fractured` cases, with
  `behaviours_checked` / `implementers_checked` so a `consistent` result
  over nothing is distinguishable from a real check.

  With `include_single_impl: true`, also `behaviours` (each project
  behaviour with its `implementer_count` and `callbacks`) and
  `single_impl`: the behaviours exactly one module implements.
  """
  @spec integrity_report(project_path(), keyword()) ::
          {:ok,
           %{
             status: String.t(),
             fractures: [map()],
             behaviours_checked: non_neg_integer(),
             implementers_checked: non_neg_integer()
           }}
  def integrity_report(project_path, opts \\ []) do
    report =
      case check_all_behaviours(project_path) do
        {:ok, :consistent} ->
          %{status: "consistent", fractures: []}

        {:error, fractures} when is_map(fractures) ->
          %{status: "fractured", fractures: format_fracture_map(fractures)}
      end

    report = Map.merge(report, behaviour_coverage(project_path))

    if Keyword.get(opts, :include_single_impl, false),
      do: {:ok, Map.merge(report, single_impl_report(project_path))},
      else: {:ok, report}
  end

  defp single_impl_report(project_path) do
    behaviours = Reader.behaviour_implementers(project_path)

    %{
      behaviours:
        Enum.map(behaviours, fn b ->
          %{
            behaviour: b.behaviour,
            implementer_count: length(b.implementers),
            callbacks: b.callbacks
          }
        end),
      single_impl:
        for %{implementers: [implementer]} = b <- behaviours do
          %{behaviour: b.behaviour, implementer: implementer, callbacks: b.callbacks}
        end
    }
  end

  @doc """
  Cytoscape-shaped topology view: nodes (with heatmap zone + fan-in/out
  + complexity + has_test) and edges from the rolled-up dependency set
  (synthesized Pass 7-11 edges visible at module level).
  """
  @spec topology_view(project_path()) ::
          {:ok,
           %{
             nodes: [map()],
             edges: [map()],
             node_count: non_neg_integer(),
             edge_count: non_neg_integer()
           }}
  def topology_view(project_path) do
    {:ok, edges} = all_dependencies_with_rollup(project_path)
    {:ok, heatmap} = heatmap(project_path)
    {:ok, fan_data} = find_fan_in_out(project_path)

    heatmap_map = Map.new(heatmap.modules, fn m -> {m.module, m} end)
    fan_map = Map.new(fan_data.modules, fn m -> {m.module, m} end)

    all_modules =
      Enum.uniq(
        Enum.map(heatmap.modules, & &1.module) ++
          Enum.flat_map(edges, fn {s, t, _} -> [s, t] end)
      )

    nodes =
      Enum.map(all_modules, fn mod ->
        h = Map.get(heatmap_map, mod, %{})
        f = Map.get(fan_map, mod, %{})
        breakdown = Map.get(h, :breakdown, %{})

        %{
          data: %{
            id: mod,
            label: mod |> String.split(".") |> Enum.slice(-2..-1) |> Enum.join("."),
            score: Map.get(h, :score, 0),
            zone: Map.get(h, :zone, "green"),
            fan_in: Map.get(f, :fan_in, 0),
            fan_out: Map.get(f, :fan_out, 0),
            complexity: Map.get(breakdown, :complexity, 0),
            has_test: Map.get(breakdown, :has_test, false)
          }
        }
      end)

    cy_edges =
      edges
      |> Enum.reject(&supervision_edge?/1)
      |> Enum.map(fn {source, target, label} ->
        %{data: %{source: source, target: target, label: render_edge_label(label)}}
      end)

    {:ok,
     %{
       nodes: nodes,
       edges: cy_edges,
       node_count: length(nodes),
       edge_count: length(cy_edges)
     }}
  end

  # Supervision edges are wiring, not dependency coupling, and they have their
  # own endpoint and Explorer view. The same reasoning `Topology.cycles/1`
  # applies to `:references`: a structural view must contain only the relation
  # it claims to show. They would also duplicate edges Pass 6 already emits as
  # `:references` for the same module pairs.
  defp supervision_edge?({_source, _target, {:supervises, _meta}}), do: true
  defp supervision_edge?(_edge), do: false

  # Edge labels are not all atoms — Passes 7-12 emit tagged tuples
  # (`{:calls, :protocol_impl}`, `{:supervises, %{...}}`). `to_string/1` raises
  # Protocol.UndefinedError on a tuple, which surfaced as a bare HTTP 500 on
  # `/api/knowledge/topology` and took the whole Graph Explorer down: the browser
  # got an empty body and failed at `r.json()`. Rendering must be total, so no
  # future edge label can break the view by existing.
  defp render_edge_label(label) when is_atom(label), do: to_string(label)
  defp render_edge_label({kind, sub}) when is_atom(kind) and is_atom(sub), do: "#{kind}:#{sub}"
  defp render_edge_label({kind, _meta}) when is_atom(kind), do: to_string(kind)
  defp render_edge_label(other), do: inspect(other)

  # Behaviour-fracture serialization. Single source of truth for both
  # `audit/1` and `integrity_report/1`; no other module should re-implement
  # this shape. (Old call sites in `Daemon.Helpers` and
  # `Giulia.MCP.Dispatch.Knowledge` removed in the same slice.)
  #
  # Each callback list (`missing`, `injected`, `optional_omitted`,
  # `heuristic_injected`) contains `{name, arity}` tuples internally;
  # the outward JSON shape is `"name/arity"` strings. Matches the
  # canonical contract HTTP clients have always seen.
  @spec format_fracture(map()) :: map()
  def format_fracture(frac) do
    fmt = fn list -> Enum.map(list, fn {name, arity} -> "#{name}/#{arity}" end) end

    %{
      implementer: frac.implementer,
      missing: fmt.(Map.get(frac, :missing, [])),
      injected: fmt.(Map.get(frac, :injected, [])),
      optional_omitted: fmt.(Map.get(frac, :optional_omitted, [])),
      heuristic_injected: fmt.(Map.get(frac, :heuristic_injected, []))
    }
  end

  defp format_fracture_map(fractures) do
    Enum.map(fractures, fn {behaviour, impl_fractures} ->
      %{behaviour: behaviour, fractures: Enum.map(impl_fractures, &format_fracture/1)}
    end)
  end

  # ============================================================================
  # Server Callbacks
  # ============================================================================

  @impl true
  def init(_) do
    Giulia.EtsKeeper.claim_or_new(@table)
    {:ok, %{}}
  end

  # --- Casts (async writes) ---

  @impl true
  def handle_cast({:metrics_ready, project_path, metrics, version}, state) do
    if version == graph_version(project_path) do
      Logger.info(
        "Metric cache warmed for #{project_path}: #{Enum.join(Map.keys(metrics), ", ")}"
      )

      # Atomic swap: replace entire cache (not merge) so stale entries can't survive
      ets_replace_metrics(project_path, metrics, version)

      # Persist metrics to CubDB (Build 102-104)
      Giulia.Persistence.Writer.persist_metrics(project_path, metrics)

      # Announced once the metrics most readers need are cached: a reader
      # reacting to the notice gets them without computing them itself.
      Giulia.Monitor.Notices.graph_ready(project_path)
    else
      Logger.info("Metric cache for #{project_path} discarded: a newer graph was published")
    end

    {:noreply, state}
  end

  @impl true
  def handle_call({:forget, project_path}, _from, state) do
    for key <- [:graph, :metrics, :metrics_version], do: :ets.delete(@table, {key, project_path})
    version = graph_version(project_path) + 1
    :ets.insert(@table, {{:graph_version, project_path}, version})
    {:reply, :ok, state}
  end

  def handle_call({:publish_graph, project_path, graph}, _from, state) do
    vertex_count = Graph.num_vertices(graph)
    edge_count = Graph.num_edges(graph)

    Logger.info(
      "Knowledge graph rebuilt for #{project_path}: #{vertex_count} vertices, #{edge_count} edges"
    )

    # Metric caches computed from the previous graph stop being served now
    # (they carry its version); the warm-up below fills the new ones.
    version = ets_put_graph(project_path, graph)

    # Persist graph to CubDB (Build 102-104)
    Giulia.Persistence.Writer.persist_graph(project_path, graph)

    # Notify ArcadeDB Indexer that the graph is ready. Async send/2 — if
    # Indexer is down or crashes mid-handle, the message vanishes
    # silently. The Indexer reconciles missed snapshots periodically
    # (see storage/arcade/indexer.ex), but we log misses here too so
    # they surface in operator logs without waiting for the next
    # reconcile tick.
    build_id = Giulia.Version.build()

    # The monitor runs no L3 processes (see Giulia.Application): there is
    # nothing to notify and nothing missed.
    case Giulia.Role.monitor?() || GenServer.whereis(Giulia.Storage.Arcade.Indexer) do
      true ->
        :ok

      nil ->
        Logger.warning(
          "[Knowledge.Store] Arcade.Indexer not registered — snapshot for " <>
            "#{project_path}@#{build_id} deferred to next reconcile"
        )

      pid ->
        send(pid, {:graph_ready, project_path, build_id})
    end

    warm_metrics(project_path, graph, version)

    {:reply, :ok, state}
  end

  def handle_call(:recompute_metrics, _from, state) do
    for project_path <- list_projects() do
      version = graph_version(project_path)
      ets_replace_metrics(project_path, %{}, version)
      warm_metrics(project_path, ets_get_graph(project_path), version)
    end

    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:restore_graph, project_path, graph}, _from, state) do
    vertex_count = Graph.num_vertices(graph)
    edge_count = Graph.num_edges(graph)

    Logger.info(
      "Knowledge graph restored from cache for #{project_path}: #{vertex_count} vertices, #{edge_count} edges"
    )

    ets_put_graph(project_path, graph)
    Giulia.Monitor.Notices.graph_ready(project_path)

    {:reply, :ok, state}
  end

  def handle_call({:restore_metrics, project_path, metrics}, _from, state) do
    Logger.info(
      "Metric cache restored from disk for #{project_path}: #{Enum.join(Map.keys(metrics), ", ")}"
    )

    # Restored with the graph restored just before them (Persistence.Loader).
    ets_put_metrics(project_path, metrics, graph_version(project_path))

    {:reply, :ok, state}
  end

  # --- Calls (sync writes) ---

  @impl true
  def handle_call({:rebuild, project_path, ast_data}, _from, state) do
    graph =
      try do
        Builder.build_graph(ast_data)
      rescue
        e ->
          Logger.error("Knowledge graph build failed: #{Exception.message(e)}")
          Graph.new(type: :directed)
      end

    version = ets_put_graph(project_path, graph)
    # Sync rebuild: compute metrics inline and atomic-swap
    metrics = Analyzer.compute_cached_metrics(graph, project_path)
    ets_replace_metrics(project_path, metrics, version)
    {:reply, :ok, state}
  end

  @impl true
  def handle_call({:add_semantic_edge, project_path, from, to, reason}, _from, state) do
    graph = ets_get_graph(project_path)
    new_graph = Graph.add_edge(graph, from, to, label: {:semantic, reason})
    ets_put_graph(project_path, new_graph)
    {:reply, :ok, state}
  end

  # ============================================================================
  # Private ETS write helpers
  # ============================================================================

  @doc "Return every project_path that has a graph stored in memory."
  @spec list_projects() :: [project_path()]
  def list_projects do
    @table
    |> :ets.match({{:graph, :"$1"}, :_})
    |> List.flatten()
  end

  @doc """
  Drop the graph and metrics of a project whose folder is about to be
  deleted. Its graph version moves on, so metrics still being computed from
  the dropped graph are discarded instead of stored.
  """
  @spec forget(project_path()) :: :ok
  def forget(project_path), do: GenServer.call(__MODULE__, {:forget, project_path})

  # Cached analysis results that embed enrichment findings and therefore go
  # stale when findings change. Only `:dead_code` attaches enrichments (via
  # `Enrichment.Consumer.attach/2` in `Metrics`); `:heatmap`, `:change_risk`,
  # `:god_modules`, and `:coupling` do not, and `pre_impact_check` is uncached.
  @enrichment_dependent_metrics [:dead_code]

  @doc """
  Telemetry handler for `[:giulia, :enrichment, :ingest]`, attached by
  `Giulia.Application` at startup. Drops the stale `:dead_code` cache for the
  just-ingested project.

  This is the cycle-free seam: `Enrichment.Ingest` only emits the event, so
  there is no `Enrichment -> Knowledge` compile-time edge. The `project` in the
  event metadata is the same resolved path `find_dead_code` caches under (both
  flow through `Giulia.Core.PathMapper.resolve_path/1`), so the key matches.

  **Must never raise.** A telemetry handler that raises is permanently detached
  by `:telemetry` for the node's lifetime — silently — after which the cache
  goes stale with no error. Both clauses are total and
  `invalidate_enrichment_dependent_caches/1` itself never raises (it guards on
  table existence and `Map.drop` is safe on an absent key).
  """
  @spec handle_enrichment_event([atom()], map(), map(), term()) :: :ok
  def handle_enrichment_event(_event, _measurements, %{project: project}, _config)
      when is_binary(project) do
    invalidate_enrichment_dependent_caches(project)
    :ok
  end

  def handle_enrichment_event(_event, _measurements, _metadata, _config), do: :ok

  @doc """
  Drop the cached analysis results that embed enrichment data for
  `project_path`, so the next read recomputes against current findings.
  Called via the telemetry handler above after an ingest changes the finding
  set.

  Scoped on purpose: only the `:dead_code` entry is cleared, leaving the
  heavy graph metrics (`:heatmap`, `:change_risk`, `:god_modules`,
  `:coupling`) cached — clearing the whole metrics map would force a full
  recompute on every ingest.

  The reduced map is also written to the L2 cache. Without that, L2 keeps
  the `:dead_code` computed before the ingest: the L1/L2 metrics check
  reports it as a mismatch once `:dead_code` is recomputed in L1, and a
  warm restore brings back findings from before the ingest.

  `project_path` must be the resolved container path the `dead_code` cache
  is keyed under (both this caller and the `dead_code` route derive it via
  `Giulia.Core.PathMapper.resolve_path/1`). Returns `:cleared` when a
  `:dead_code` entry was present, `:absent` otherwise — `:absent` is normal
  (dead_code may never have been queried) and never an error.
  """
  @spec invalidate_enrichment_dependent_caches(project_path()) :: :cleared | :absent
  def invalidate_enrichment_dependent_caches(project_path) when is_binary(project_path) do
    case :ets.whereis(@table) do
      :undefined ->
        :absent

      _tid ->
        case :ets.lookup(@table, {:metrics, project_path}) do
          [{_key, %{dead_code: _} = metrics}] ->
            remaining = Map.drop(metrics, @enrichment_dependent_metrics)
            :ets.insert(@table, {{:metrics, project_path}, remaining})
            Giulia.Persistence.Writer.persist_metrics(project_path, remaining)
            :cleared

          [{_key, _metrics}] ->
            :absent

          [] ->
            :absent
        end
    end
  end

  # Heavy metrics computed in the background; {:metrics_ready, ...} stores
  # them if the graph is still the one they were computed from.
  defp warm_metrics(project_path, graph, version) do
    store_pid = self()

    Task.Supervisor.start_child(Giulia.TaskSupervisor, fn ->
      metrics = Analyzer.compute_cached_metrics(graph, project_path)
      GenServer.cast(store_pid, {:metrics_ready, project_path, metrics, version})
    end)
  end

  defp ets_get_graph(project_path) do
    case :ets.lookup(@table, {:graph, project_path}) do
      [{_, graph}] -> graph
      [] -> Graph.new(type: :directed)
    end
  end

  @doc """
  The version of the graph published for `project_path`: it increases with
  every graph written (publish, restore, semantic edge). Metric caches carry
  the version they were computed from and are used only while it is current.
  """
  @spec graph_version(project_path()) :: non_neg_integer()
  def graph_version(project_path) do
    case :ets.lookup(@table, {:graph_version, project_path}) do
      [{_, version}] -> version
      [] -> 0
    end
  end

  @doc """
  Whether the metric cache holds the heatmap computed from the graph
  currently published: after a rebuild it is false until the warm-up (or a
  reader) has computed it, and readers of the heatmap then compute it
  themselves.
  """
  @spec metrics_current?(project_path()) :: boolean()
  def metrics_current?(project_path) do
    with [{_, metrics}] <- :ets.lookup(@table, {:metrics, project_path}),
         [{_, version}] <- :ets.lookup(@table, {:metrics_version, project_path}) do
      version == graph_version(project_path) and Map.has_key?(metrics, :heatmap)
    else
      _ -> false
    end
  end

  # The graph and its version are written in one insert, atomically.
  defp ets_put_graph(project_path, graph) do
    version = graph_version(project_path) + 1

    :ets.insert(@table, [
      {{:graph, project_path}, graph},
      {{:graph_version, project_path}, version}
    ])

    version
  end

  defp ets_put_metrics(project_path, metrics, version) do
    current =
      with [{_, existing}] <- :ets.lookup(@table, {:metrics, project_path}),
           [{_, ^version}] <- :ets.lookup(@table, {:metrics_version, project_path}) do
        existing
      else
        _ -> %{}
      end

    ets_replace_metrics(project_path, Map.merge(current, metrics), version)
  end

  defp ets_replace_metrics(project_path, metrics, version) do
    :ets.insert(@table, [
      {{:metrics, project_path}, metrics},
      {{:metrics_version, project_path}, version}
    ])
  end
end
