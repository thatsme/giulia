defmodule Giulia.Monitor.Panels do
  @moduledoc """
  The data behind the panels of the monitor interface, one function per
  panel, run on the node that holds the index (the worker).

  The interface runs on the monitor and calls these functions on the
  worker with `:erpc`, one call per panel. Each reads through the same
  layers as the REST and MCP surfaces: `Giulia.Daemon.Edge` for the path
  and the scan readiness, then `Giulia.Knowledge.Store` or
  `Giulia.Knowledge.Facade`. Reads of the index are guarded by
  `Giulia.Daemon.Consistency` under the endpoint the panel corresponds to,
  so a panel answers from one consistent index.

  Results are plain data. Failures are returned, never raised:

    * `{:error, :missing_path}`: no project path given;
    * `{:not_ready, info}`: the project is not indexed or is being
      scanned (`info` as from `Giulia.Daemon.Edge.resolve_ready/1`);
    * `{:error, {:not_found, module}}`: the module is not in the graph;
    * `{:error, {:invalid_depth, depth}}`: a depth outside 0..3;
    * `{:error, {:unknown_analysis, kind}}`: not one of `analyses/0`;
    * `{:error, message}`: the index kept changing during the read.
  """

  alias Giulia.Daemon.{Consistency, Edge}
  alias Giulia.Enrichment.Reader
  alias Giulia.Knowledge.{Facade, Store}

  @max_depth 3

  @analyses [
    :cycles,
    :god_modules,
    :facades,
    :dead_code,
    :unprotected_hubs,
    :otp_risks,
    :single_impl,
    :isolated_complexity,
    :orphan_specs,
    :duplicates,
    :undefined_calls
  ]

  @type not_ready :: {:not_ready, Edge.ready_info()}
  @type failure ::
          {:error, :missing_path}
          | not_ready()
          | {:error, {:not_found, String.t()}}
          | {:error, {:invalid_depth, term()}}
          | {:error, {:unknown_analysis, term()}}
          | {:error, String.t()}

  @doc "The analyses `analysis/2` accepts."
  @spec analyses() :: [atom()]
  def analyses, do: @analyses

  @doc "The largest depth `neighbourhood/3` accepts."
  @spec max_depth() :: pos_integer()
  def max_depth, do: @max_depth

  @doc """
  The projects this node knows, sorted: those with a project context and
  those with a graph (as `GET /api/projects`, paths only).
  """
  @spec projects() :: [String.t()]
  def projects do
    Giulia.Core.ContextManager.list_projects()
    |> Enum.map(& &1.path)
    |> Enum.concat(Store.list_projects())
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  The known vulnerabilities of each project this node knows, in one line
  (`Giulia.Advisories.summary/3`), as `{path, summary}` in the order of
  `projects/0`.
  """
  @spec vulnerabilities() :: [{String.t(), Giulia.Advisories.summary()}]
  def vulnerabilities do
    projects()
    |> Task.async_stream(&{&1, Giulia.Advisories.summary(&1)}, timeout: :infinity)
    |> Enum.map(fn {:ok, line} -> line end)
  end

  @doc """
  Panels A and C: the index status of the project (as `GET /api/index/status`)
  and, when the project is ready, its graph counts (as
  `GET /api/knowledge/stats`; `nil` otherwise). `metrics_ready` tells
  whether the metrics of the current graph are cached: right after a
  rebuild the project is ready but its metrics are still being computed.
  `scans` are the project's recent scans, newest first (panel C,
  `Giulia.Context.Indexer.scan_history/1`).
  """
  @spec status(String.t() | nil) ::
          {:ok,
           %{
             status: map(),
             stats: map() | nil,
             metrics_ready: boolean(),
             scans: [Giulia.Context.ScanLog.entry()],
             ingests: [map()]
           }}
  def status(raw_path) do
    status = Giulia.Context.Indexer.status_with_cache(raw_path)

    {scans, ingests} =
      case status.project_path do
        nil -> {[], []}
        path -> {Giulia.Context.Indexer.scan_history(path), Reader.ingests(path)}
      end

    {stats, metrics_ready} =
      case Edge.resolve_ready(%{"path" => raw_path}) do
        {:ok, path} -> {Store.stats(path), Store.metrics_current?(path)}
        _ -> {nil, false}
      end

    {:ok,
     %{status: status, stats: stats, metrics_ready: metrics_ready, scans: scans, ingests: ingests}}
  end

  @doc """
  The project's own modules (those with a file in the project), sorted, to
  choose a focus from.
  """
  @spec modules(String.t() | nil) :: {:ok, [String.t()]} | failure()
  def modules(raw_path) do
    with {:ok, path} <- resolve(raw_path) do
      guarded("GET /api/knowledge/heatmap", raw_path, fn ->
        own =
          for {module, file} <- module_files(path), file != nil, do: module

        {:ok, Enum.sort(own)}
      end)
    end
  end

  @doc """
  Panel D: `focus` and the modules within `depth` edges of it, in either
  direction.

  Options:

    * `:depth` (default 1, 0..3);
    * `:exclude` — project-relative path prefixes (e.g. `"test/"`); a
      module whose file starts with one of them is left out, and the walk
      does not pass through it;
    * `:include_external` (default `false`) — whether modules outside the
      project (behaviours from Elixir, OTP or a dependency that the graph
      holds because project modules implement them) are kept.

  `focus` itself is always included.

  Nodes carry the topology fields (`id`, `label`, `score`, `zone`,
  `fan_in`, `fan_out`, `complexity`, `has_test`), the project-relative
  `file` (`nil` for a module outside the project) and `distance` from
  `focus`.
  Edges are every edge with at least one end among the nodes, so a client
  can connect new nodes to those it already shows; it keeps those whose
  two ends it shows.
  """
  @spec neighbourhood(String.t() | nil, String.t(), keyword()) ::
          {:ok, %{focus: String.t(), nodes: [map()], edges: [map()]}} | failure()
  def neighbourhood(raw_path, focus, opts \\ []) do
    depth = Keyword.get(opts, :depth, 1)
    exclude = Keyword.get(opts, :exclude, [])
    external = Keyword.get(opts, :include_external, false)

    with :ok <- check_depth(depth),
         {:ok, path} <- resolve(raw_path) do
      guarded("GET /api/knowledge/topology", raw_path, fn ->
        read_neighbourhood(path, focus, depth, &left_out?(&1, exclude, external))
      end)
    end
  end

  # A module outside the project has no project file.
  defp left_out?(nil, _prefixes, external), do: not external

  defp left_out?(file, prefixes, _external),
    do: Enum.any?(prefixes, &String.starts_with?(file, &1))

  defp check_depth(depth) when is_integer(depth) and depth in 0..@max_depth, do: :ok
  defp check_depth(depth), do: {:error, {:invalid_depth, depth}}

  defp read_neighbourhood(path, focus, depth, left_out?) do
    {:ok, view} = Store.topology_view(path)
    files = module_files(path)
    nodes = Map.new(view.nodes, fn %{data: data} -> {data.id, data} end)

    if Map.has_key?(nodes, focus) do
      edges = Enum.map(view.edges, & &1.data)

      kept =
        nodes
        |> Map.keys()
        |> Enum.reject(&(&1 != focus and left_out?.(files[&1])))
        |> MapSet.new()

      distances = walk(focus, depth, adjacency(edges, kept))

      {:ok,
       %{
         focus: focus,
         nodes:
           Enum.map(distances, fn {id, distance} ->
             nodes[id]
             |> Map.put(:file, files[id])
             |> Map.put(:distance, distance)
           end),
         edges:
           Enum.filter(edges, fn e ->
             Map.has_key?(distances, e.source) or Map.has_key?(distances, e.target)
           end)
       }}
    else
      {:error, {:not_found, focus}}
    end
  end

  # module => project-relative file; nil for a module outside the project
  # (the heatmap gives those no file, or "unknown")
  defp module_files(path) do
    {:ok, heatmap} = Store.heatmap(path)
    Map.new(heatmap.modules, fn m -> {m.module, relative(m[:file], path)} end)
  end

  defp relative(file, path) when is_binary(file) do
    if String.starts_with?(file, path <> "/"), do: Path.relative_to(file, path)
  end

  defp relative(_file, _path), do: nil

  defp adjacency(edges, kept) do
    Enum.reduce(edges, %{}, fn %{source: s, target: t}, acc ->
      if s in kept and t in kept do
        acc
        |> Map.update(s, [t], &[t | &1])
        |> Map.update(t, [s], &[s | &1])
      else
        acc
      end
    end)
  end

  # Breadth-first: module => distance from `focus`, up to `depth`.
  defp walk(focus, depth, adjacency) do
    Enum.reduce(1..depth//1, {%{focus => 0}, [focus]}, fn distance, {seen, frontier} ->
      next =
        frontier
        |> Enum.flat_map(&Map.get(adjacency, &1, []))
        |> Enum.reject(&Map.has_key?(seen, &1))
        |> Enum.uniq()

      {Enum.reduce(next, seen, &Map.put(&2, &1, distance)), next}
    end)
    |> elem(0)
  end

  @doc """
  Panel E: what the index holds on `module`: the module details text (as
  `GET /api/index/module_details`), its heatmap entry, its change-risk
  entry (`nil` when the module is not among the ranked ones), and the
  runtime hot spots of this node attributed to it, and the external-tool
  findings (Credo, Dialyzer, Sobelow, coverage) on the module and its
  functions: `tools` are the tools ingested for the project, `list` the
  findings, errors first, each with its `tool`. Unresolved calls come
  from `analysis(path, :undefined_calls)`, which the client loads once per
  graph: computing them takes seconds.
  """
  @spec module_details(String.t() | nil, String.t()) ::
          {:ok,
           %{
             module: String.t(),
             details: String.t(),
             heatmap: map(),
             change_risk: map() | nil,
             hot_spots: [map()],
             findings: %{tools: [atom()], list: [map()]}
           }}
          | failure()
  def module_details(raw_path, module) do
    with {:ok, path} <- resolve(raw_path) do
      guarded("GET /api/index/module_details", raw_path, fn ->
        read_module_details(path, module)
      end)
    end
  end

  defp read_module_details(path, module) do
    {:ok, heatmap} = Store.heatmap(path)

    case Enum.find(heatmap.modules, &(&1.module == module)) do
      nil ->
        {:error, {:not_found, module}}

      entry ->
        {:ok, risk} = Store.change_risk_score(path)

        {:ok,
         %{
           module: module,
           details: Giulia.Context.Store.Formatter.module_details(path, module),
           heatmap: entry,
           change_risk: Enum.find(risk.modules, &(&1.module == module)),
           hot_spots: hot_spots(path, module),
           findings: tool_findings(path, module)
         }}
    end
  end

  defp tool_findings(path, module) do
    by_tool = Reader.fetch_for_module_and_functions(path, module)

    list =
      by_tool
      |> Enum.flat_map(fn {tool, findings} -> Enum.map(findings, &Map.put(&1, :tool, tool)) end)
      |> Enum.sort_by(&{severity_rank(&1[:severity]), &1.tool, &1[:function] || "", &1[:line] || 0})

    %{tools: by_tool |> Map.keys() |> Enum.sort(), list: list}
  end

  defp severity_rank(:error), do: 0
  defp severity_rank(:warning), do: 1
  defp severity_rank(_info), do: 2

  defp hot_spots(path, module) do
    case Giulia.Runtime.Inspector.hot_spots(:local, path) do
      {:ok, spots} -> Enum.filter(spots, &(&1.module == module))
      {:error, _reason} -> []
    end
  end

  @doc """
  Panel G: the project's static supervision tree, as
  `GET /api/knowledge/supervision` returns it (`roots`, nested
  `children`; `edges` carry each supervisor's strategy).
  """
  @spec supervision(String.t() | nil) :: {:ok, map()} | failure()
  def supervision(raw_path) do
    with {:ok, path} <- resolve(raw_path) do
      guarded("GET /api/knowledge/supervision", raw_path, fn ->
        Facade.supervision(path, %{})
      end)
    end
  end

  @doc """
  Panel F and the graph overlay: the result of one analysis, as the
  matching REST endpoint returns it (`result`), and the modules it names
  (`modules`), for the overlay and for focusing the graph.

  | kind | endpoint |
  |---|---|
  | `:cycles` | `GET /api/knowledge/cycles` |
  | `:god_modules`, `:facades` | `GET /api/knowledge/god_modules?include_facades=true` |
  | `:dead_code` | `GET /api/knowledge/dead_code` |
  | `:unprotected_hubs` | `GET /api/knowledge/unprotected_hubs` |
  | `:otp_risks` | `GET /api/knowledge/otp_risks` |
  | `:single_impl` | `GET /api/knowledge/integrity?include_single_impl=true` |
  | `:isolated_complexity` | `GET /api/knowledge/heatmap?risk_type=isolated_complexity` |
  | `:orphan_specs` | `GET /api/knowledge/orphan_specs` |
  | `:duplicates` | `GET /api/knowledge/duplicates` |
  | `:undefined_calls` | `GET /api/knowledge/undefined_calls` |

  `:duplicates` answers `{:error, message}` where embeddings are not
  available (the monitor node runs none).
  """
  @spec analysis(String.t() | nil, atom()) ::
          {:ok, %{kind: atom(), modules: [String.t()], result: map()}} | failure()
  def analysis(raw_path, kind) when kind in @analyses do
    with {:ok, path} <- resolve(raw_path) do
      guarded(endpoint(kind), raw_path, fn ->
        with {:ok, result} <- run(kind, path) do
          {:ok, %{kind: kind, modules: named_modules(kind, result, path), result: result}}
        end
      end)
    end
  end

  def analysis(_raw_path, kind), do: {:error, {:unknown_analysis, kind}}

  defp endpoint(:facades), do: "GET /api/knowledge/god_modules"
  defp endpoint(:single_impl), do: "GET /api/knowledge/integrity"
  defp endpoint(:isolated_complexity), do: "GET /api/knowledge/heatmap"
  defp endpoint(kind), do: "GET /api/knowledge/" <> Atom.to_string(kind)

  defp run(:cycles, path), do: Store.find_cycles(path)
  defp run(:god_modules, path), do: Store.find_god_modules(path, include_facades: true)
  defp run(:facades, path), do: Store.find_god_modules(path, include_facades: true)
  defp run(:dead_code, path), do: Store.find_dead_code(path, [])
  defp run(:unprotected_hubs, path), do: Facade.unprotected_hubs(path, %{})
  defp run(:otp_risks, path), do: Facade.otp_risks(path, %{})
  defp run(:single_impl, path), do: Store.integrity_report(path, include_single_impl: true)
  defp run(:isolated_complexity, path), do: Store.heatmap(path, risk_type: "isolated_complexity")
  defp run(:orphan_specs, path), do: Store.find_orphan_specs(path)
  defp run(:undefined_calls, path), do: Facade.undefined_calls(path, %{})

  defp run(:duplicates, path) do
    case Facade.duplicates(path, %{}) do
      {:error, :embedding_unavailable} -> {:error, Facade.embedding_unavailable_message()}
      other -> other
    end
  end

  defp named_modules(:cycles, result, _path), do: unique(List.flatten(result.cycles))

  defp named_modules(:god_modules, result, _path),
    do: unique(Enum.map(result.modules, & &1.module))

  defp named_modules(:facades, result, _path), do: unique(Enum.map(result.facades, & &1.module))
  defp named_modules(:dead_code, result, _path), do: unique(Enum.map(result.dead, & &1.module))

  defp named_modules(:unprotected_hubs, result, _path),
    do: unique(Enum.map(result.modules, & &1.module))

  defp named_modules(:otp_risks, result, _path) do
    result.by_check
    |> Map.values()
    |> List.flatten()
    |> Enum.map(& &1.module)
    |> unique()
  end

  defp named_modules(:single_impl, result, _path),
    do: unique(Enum.map(result.single_impl, & &1.behaviour))

  defp named_modules(:isolated_complexity, result, _path),
    do: unique(Enum.map(result.modules, & &1.module))

  defp named_modules(:orphan_specs, result, _path),
    do: unique(Enum.map(result.orphans, & &1.module))

  defp named_modules(:duplicates, result, _path) do
    result.clusters
    |> Enum.flat_map(& &1.members)
    |> Enum.map(& &1.metadata.module)
    |> unique()
  end

  # Findings carry the file they are in: every module of that file.
  defp named_modules(:undefined_calls, result, path) do
    files = Enum.map(result.findings, & &1.path)
    {:ok, heatmap} = Store.heatmap(path)

    heatmap.modules
    |> Enum.filter(&(&1[:file] in files))
    |> Enum.map(& &1.module)
    |> unique()
  end

  defp unique(modules), do: modules |> Enum.reject(&is_nil/1) |> Enum.uniq() |> Enum.sort()

  defp resolve(raw_path), do: Edge.resolve_ready(%{"path" => raw_path})

  defp guarded(endpoint, raw_path, fun),
    do: Consistency.run_tool(endpoint, %{"path" => raw_path}, fun)
end
