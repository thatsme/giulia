defmodule Giulia.MonitorWeb.MonitorLive do
  @moduledoc """
  The graph page of the monitor interface (`/ui`): project status and
  recent scans (panels A and C), the graph canvas (D), module details (E),
  analysis lists (F) and the supervision tree (G) for one project of the
  worker. The request feed (B) is its own page,
  `Giulia.MonitorWeb.RequestsLive`.

  Data comes from `Giulia.Monitor.Panels` on the worker node
  (`Giulia.MonitorWeb.Remote`). The page follows the worker's notices
  (`Giulia.Monitor.Notices`): after a graph is published for the project
  shown, status, graph and analysis are read again and only the
  difference is pushed to the canvas; after a graph is published for any
  project, the project list is read again. Opening a project shows it at
  once and reads its status, modules and graph in the background. The status is also read every
  10 s, in the background; should a notice be missed, the page reloads
  when that status shows the project's metrics ready.

  The URL carries the project and the focus module
  (`/ui?project=/projects/App&focus=App.Repo`).

  Per viewer the server keeps the modules and edges loaded for the canvas
  and what the browser was sent (`sent`, element id => data); the graph
  itself stays on the worker.
  """

  use Phoenix.LiveView

  alias Giulia.Monitor.{Notices, Panels}
  alias Giulia.MonitorWeb.{GraphView, PanelComponents, Remote}

  @analysis_timeout 120_000
  @status_every_ms 10_000
  @default_exclude "test/"
  @default_max_nodes 300
  @analysis_kinds Map.new(Panels.analyses(), &{Atom.to_string(&1), &1})

  @impl true
  def mount(_params, _session, socket) do
    worker = Remote.worker()

    if connected?(socket) do
      Notices.subscribe_graph(worker)
      schedule_status()
    end

    {projects, error} =
      case Remote.call(worker, Panels, :projects, []) do
        projects when is_list(projects) -> {projects, nil}
        error -> {[], error}
      end

    {:ok,
     socket
     |> assign(
       worker: worker,
       projects: projects,
       project: nil,
       error: error,
       status: nil,
       modules: [],
       sent: %{},
       ready_at: nil,
       supervision: nil,
       loading: nil
     )
     |> reset_graph(nil)
     |> reset_analysis()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    project = blank_to_nil(params["project"])
    focus = blank_to_nil(params["focus"])

    cond do
      project == nil ->
        {:noreply,
         socket |> assign(project: nil, loading: nil) |> reset_graph(nil) |> reset_analysis()}

      project != socket.assigns.project ->
        {:noreply, open_project(socket, project, focus)}

      focus != nil and focus != socket.assigns.focus ->
        {:noreply,
         socket |> assign(loading: nil) |> reset_graph(focus) |> load_graph() |> show_focus()}

      true ->
        {:noreply, socket}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <PanelComponents.header
      page={:graph}
      projects={@projects}
      project={@project}
      worker={@worker}
      error={if(@project, do: nil, else: @error)}
    />
    <main :if={@project} class="grid">
      <PanelComponents.status_panel status={@status} loading={@loading != nil} />
      <PanelComponents.graph_panel
        focus={@focus}
        depth={@depth}
        max_depth={Panels.max_depth()}
        exclude={@exclude}
        external={@external}
        group_depth={@group_depth}
        edge_kinds={edge_kinds(@edges, @hidden_kinds)}
        hidden_kinds={@hidden_kinds}
        min_fan_in={@min_fan_in}
        min_fan_out={@min_fan_out}
        max_nodes={@max_nodes}
        left_out={if(@view, do: @view.left_out, else: 0)}
        modules={@modules}
        error={@error}
        preparing={preparing?(@error, @status)}
        ready_at={@ready_at}
        loading={@loading}
      />
      <PanelComponents.details_panel details={@details} unresolved={@unresolved} />
      <PanelComponents.analysis_panel
        kinds={Panels.analyses()}
        kind={@analysis_kind}
        analysis={@analysis}
      />
      <PanelComponents.supervision_panel supervision={@supervision} modules={@modules} />
    </main>
    <p :if={!@project} class="hint">Choose a project.</p>
    """
  end

  # ---------------------------------------------------------------------------
  # Events from the page
  # ---------------------------------------------------------------------------

  @impl true
  def handle_event("project", %{"project" => project}, socket) do
    {:noreply, push_patch(socket, to: ui_path(project, nil))}
  end

  def handle_event("focus", %{"module" => module}, socket) do
    {:noreply, push_patch(socket, to: ui_path(socket.assigns.project, module))}
  end

  def handle_event("graph_options", params, socket) do
    {:noreply, apply_graph_options(socket, params)}
  end

  def handle_event("reset_graph", _params, socket) do
    {:noreply, socket |> reset_graph(socket.assigns.focus) |> load_graph()}
  end

  def handle_event(event, %{"id" => "group:" <> prefix}, socket)
      when event in ["select", "expand"] do
    {:noreply,
     socket
     |> assign(open_groups: MapSet.put(socket.assigns.open_groups, prefix))
     |> push_view()}
  end

  def handle_event("select", %{"id" => module}, socket) do
    {:noreply, select_module(socket, module)}
  end

  def handle_event("expand", %{"id" => module}, socket) do
    {:noreply, expand_module(socket, module)}
  end

  def handle_event("analysis", %{"kind" => kind}, socket) do
    case Map.fetch(@analysis_kinds, kind) do
      {:ok, kind} -> {:noreply, start_analysis(socket, kind)}
      :error -> {:noreply, assign(socket, analysis: {:error, {:unknown_analysis, kind}})}
    end
  end

  def handle_event("clear_analysis", _params, socket) do
    {:noreply, socket |> reset_analysis() |> push_overlay()}
  end

  # ---------------------------------------------------------------------------
  # Notices, timers and background reads
  # ---------------------------------------------------------------------------

  # A graph published for any project: the list may have a new project.
  @impl true
  def handle_info({:graph_ready, project}, socket) do
    socket = refresh_projects(socket)

    if project == socket.assigns.project,
      do: {:noreply, reload_project(socket)},
      else: {:noreply, socket}
  end

  def handle_info(:refresh_status, socket) do
    schedule_status()
    {:noreply, if(socket.assigns.project, do: start_status(socket), else: socket)}
  end

  @impl true
  # Applied only while this load is the current one: another project, or a
  # focus chosen meanwhile, makes it stale.
  def handle_async(:open, {:ok, {project, read}}, %{assigns: %{loading: project}} = socket) do
    {:noreply,
     socket
     |> assign(loading: nil, focus: read.focus)
     |> apply_read(:status, read.status)
     |> apply_read(:modules, read.modules)
     |> apply_graph(read.graph)
     |> apply_details(read.focus, read.details)
     |> start_unresolved()
     |> start_supervision()}
  end

  def handle_async(:open, {:ok, _stale}, socket), do: {:noreply, socket}

  def handle_async(:open, {:exit, reason}, socket) do
    {:noreply, assign(socket, loading: nil, error: {:error, {:worker_unreachable, reason}})}
  end

  def handle_async(
        :status,
        {:ok, {project, {:ok, status}}},
        %{assigns: %{project: project}} = socket
      ) do
    socket = assign(socket, status: status)

    # A notice missed while the page waited for the project: the status
    # shows its metrics ready, so the graph can be read now.
    if match?({:not_ready, _}, socket.assigns.error) and status.metrics_ready,
      do: {:noreply, reload_project(socket)},
      else: {:noreply, socket}
  end

  def handle_async(:status, {:ok, {project, error}}, %{assigns: %{project: project}} = socket) do
    {:noreply, assign(socket, status: nil, error: error)}
  end

  def handle_async(:status, {:ok, _stale}, socket), do: {:noreply, socket}

  def handle_async(:status, {:exit, reason}, socket) do
    {:noreply, assign(socket, error: {:error, {:worker_unreachable, reason}})}
  end

  def handle_async(:analysis, {:ok, {project, result}}, %{assigns: %{project: project}} = socket) do
    {:noreply, socket |> assign(analysis: result) |> push_overlay()}
  end

  def handle_async(:analysis, {:ok, _stale}, socket), do: {:noreply, socket}

  def handle_async(:analysis, {:exit, reason}, socket) do
    {:noreply, assign(socket, analysis: {:error, {:analysis_crashed, reason}})}
  end

  def handle_async(
        :unresolved,
        {:ok, {project, result}},
        %{assigns: %{project: project}} = socket
      ) do
    unresolved =
      case result do
        {:ok, %{result: %{findings: findings}}} -> {:ok, Enum.group_by(findings, & &1.path)}
        error -> error
      end

    {:noreply, assign(socket, unresolved: unresolved)}
  end

  def handle_async(:unresolved, {:ok, _stale}, socket), do: {:noreply, socket}

  def handle_async(
        :supervision,
        {:ok, {project, result}},
        %{assigns: %{project: project}} = socket
      ) do
    {:noreply, assign(socket, supervision: result)}
  end

  def handle_async(:supervision, {:ok, _stale}, socket), do: {:noreply, socket}

  def handle_async(:supervision, {:exit, reason}, socket) do
    {:noreply, assign(socket, supervision: {:error, {:analysis_crashed, reason}})}
  end

  def handle_async(:unresolved, {:exit, reason}, socket) do
    {:noreply, assign(socket, unresolved: {:error, {:analysis_crashed, reason}})}
  end

  # ---------------------------------------------------------------------------
  # Project
  # ---------------------------------------------------------------------------

  # The project is shown at once and the previous graph cleared; its
  # status, modules, focus neighbourhood and focus details are read in the
  # background (`handle_async(:open, ...)`), so the page answers while a
  # busy worker takes its time.
  defp open_project(socket, project, focus) do
    socket =
      socket
      |> assign(
        project: project,
        error: nil,
        ready_at: nil,
        status: nil,
        modules: [],
        supervision: nil,
        loading: project
      )
      |> reset_analysis()
      |> reset_graph(focus)
      |> push_view()

    %{worker: worker, depth: depth, exclude: exclude, external: external} = socket.assigns
    opts = [depth: depth, exclude: Remote.split_list(exclude), include_external: external]

    start_async(socket, :open, fn -> {project, read_project(worker, project, focus, opts)} end)
  end

  defp read_project(worker, project, focus, opts) do
    status = Remote.call(worker, Panels, :status, [project])
    modules = Remote.call(worker, Panels, :modules, [project])
    focus = focus || default_focus(%{status: ok_or(status, nil), modules: ok_or(modules, [])})
    graph = if focus, do: Remote.call(worker, Panels, :neighbourhood, [project, focus, opts])

    details =
      if match?({:ok, _}, graph),
        do: Remote.call(worker, Panels, :module_details, [project, focus])

    %{status: status, modules: modules, focus: focus, graph: graph, details: details}
  end

  defp ok_or({:ok, value}, _default), do: value
  defp ok_or(_error, default), do: default

  defp apply_read(socket, :status, {:ok, status}), do: assign(socket, status: status)
  defp apply_read(socket, :status, error), do: assign(socket, status: nil, error: error)
  defp apply_read(socket, :modules, {:ok, modules}), do: assign(socket, modules: modules)
  defp apply_read(socket, :modules, error), do: assign(socket, modules: [], error: error)

  defp apply_graph(socket, nil), do: push_view(socket)

  defp apply_graph(socket, {:ok, view}) do
    {loaded, edges} = merge({%{}, []}, view)

    socket
    |> assign(loaded: mark_focus(loaded, socket.assigns.focus), edges: edges, error: nil)
    |> push_view()
  end

  defp apply_graph(socket, error), do: socket |> assign(error: error) |> push_view()

  defp apply_details(socket, _focus, nil), do: socket

  defp apply_details(socket, focus, {:ok, details}),
    do: socket |> assign(selected: focus, details: {:ok, details}) |> push_view()

  defp apply_details(socket, focus, error), do: assign(socket, selected: focus, details: error)

  defp refresh_projects(socket) do
    case Remote.call(socket.assigns.worker, Panels, :projects, []) do
      projects when is_list(projects) -> assign(socket, projects: projects)
      _error -> socket
    end
  end

  # After a graph is published for the project: everything read again.
  defp reload_project(socket) do
    socket =
      socket
      |> assign(error: nil, ready_at: DateTime.utc_now())
      |> load_status()
      |> load_modules()
      |> choose_focus()
      |> load_graph()
      |> start_unresolved()
      |> start_supervision()

    case socket.assigns.analysis_kind do
      nil -> socket
      kind -> start_analysis(socket, kind)
    end
  end

  # The worker reports the project ready (it has its graph counts) while
  # the page still waits for its metrics. A project never indexed is idle
  # too, without counts.
  defp preparing?({:not_ready, _info}, %{stats: %{}}), do: true
  defp preparing?(_error, _status), do: false

  # The focus module is also shown in the Module panel, once it is drawn.
  defp show_focus(%{assigns: %{focus: focus, error: nil}} = socket) when is_binary(focus),
    do: select_module(socket, focus)

  defp show_focus(socket), do: socket

  # Read directly when a project opens (the default focus depends on it).
  defp load_status(socket) do
    case Remote.call(socket.assigns.worker, Panels, :status, [socket.assigns.project]) do
      {:ok, status} -> assign(socket, status: status)
      error -> assign(socket, status: nil, error: error)
    end
  end

  # The periodic read, in the background: a busy worker does not hold the page.
  defp start_status(socket) do
    %{worker: worker, project: project} = socket.assigns

    start_async(socket, :status, fn ->
      {project, Remote.call(worker, Panels, :status, [project])}
    end)
  end

  defp load_modules(socket) do
    case Remote.call(socket.assigns.worker, Panels, :modules, [socket.assigns.project]) do
      {:ok, modules} -> assign(socket, modules: modules)
      error -> assign(socket, modules: [], error: error)
    end
  end

  # A page opened before the project was ready has no focus yet.
  defp choose_focus(%{assigns: %{focus: nil}} = socket),
    do: reset_graph(socket, default_focus(socket.assigns))

  defp choose_focus(socket), do: socket

  # The most connected module of the project, else its first module.
  defp default_focus(%{status: %{stats: %{hubs: hubs}}, modules: modules}) do
    known = MapSet.new(modules)

    Enum.find_value(hubs, List.first(modules), fn {module, _degree} ->
      if module in known, do: module
    end)
  end

  defp default_focus(%{modules: modules}), do: List.first(modules)

  # ---------------------------------------------------------------------------
  # Graph
  # ---------------------------------------------------------------------------

  defp reset_graph(socket, focus) do
    assign(socket,
      focus: focus,
      depth: Map.get(socket.assigns, :depth, 1),
      exclude: Map.get(socket.assigns, :exclude, @default_exclude),
      external: Map.get(socket.assigns, :external, false),
      group_depth: Map.get(socket.assigns, :group_depth),
      hidden_kinds: Map.get(socket.assigns, :hidden_kinds, MapSet.new()),
      min_fan_in: Map.get(socket.assigns, :min_fan_in, 0),
      min_fan_out: Map.get(socket.assigns, :min_fan_out, 0),
      max_nodes: Map.get(socket.assigns, :max_nodes, @default_max_nodes),
      expansions: [],
      open_groups: MapSet.new(),
      loaded: %{},
      edges: [],
      view: nil,
      selected: nil,
      details: nil
    )
  end

  # Reads the focus neighbourhood and every expansion again, then pushes
  # the difference to the canvas.
  defp load_graph(%{assigns: %{focus: nil}} = socket), do: push_view(socket)

  defp load_graph(socket) do
    %{focus: focus, depth: depth, expansions: expansions} = socket.assigns

    case neighbourhood(socket, focus, depth) do
      {:ok, view} ->
        {loaded, edges} =
          Enum.reduce(expansions, merge({%{}, []}, view), fn module, acc ->
            case neighbourhood(socket, module, 1) do
              {:ok, more} -> merge(acc, more)
              _gone -> acc
            end
          end)

        socket
        |> assign(loaded: mark_focus(loaded, focus), edges: edges, error: nil)
        |> push_view()

      error ->
        socket
        |> assign(loaded: %{}, edges: [], error: error)
        |> push_view()
    end
  end

  defp expand_module(socket, module) do
    case neighbourhood(socket, module, 1) do
      {:ok, view} ->
        {loaded, edges} = merge({socket.assigns.loaded, socket.assigns.edges}, view)

        socket
        |> assign(
          loaded: loaded,
          edges: edges,
          expansions: Enum.uniq(socket.assigns.expansions ++ [module])
        )
        |> push_view()

      error ->
        assign(socket, error: error)
    end
  end

  defp neighbourhood(socket, module, depth) do
    Remote.call(socket.assigns.worker, Panels, :neighbourhood, [
      socket.assigns.project,
      module,
      [
        depth: depth,
        exclude: Remote.split_list(socket.assigns.exclude),
        include_external: socket.assigns.external
      ]
    ])
  end

  defp merge({loaded, edges}, %{nodes: nodes, edges: more}) do
    {Enum.reduce(nodes, loaded, &Map.put_new(&2, &1.id, Map.delete(&1, :distance))),
     Enum.uniq(edges ++ more)}
  end

  defp mark_focus(loaded, focus) do
    case loaded do
      %{^focus => data} -> Map.put(loaded, focus, Map.put(data, :focus, true))
      _ -> loaded
    end
  end

  defp push_view(socket) do
    %{loaded: loaded, edges: edges, focus: focus, selected: selected} = socket.assigns

    view =
      GraphView.render(loaded, edges,
        group_depth: socket.assigns.group_depth,
        expanded: socket.assigns.open_groups,
        keep: MapSet.new(Enum.reject([focus, selected], &is_nil/1)),
        hidden_kinds: socket.assigns.hidden_kinds,
        min_fan_in: socket.assigns.min_fan_in,
        min_fan_out: socket.assigns.min_fan_out,
        max_nodes: socket.assigns.max_nodes
      )

    patch = GraphView.diff(socket.assigns.sent, view)

    socket
    |> assign(view: view, sent: patch.sent)
    |> push_patch_event(patch)
    |> push_overlay()
  end

  # Nothing changed, nothing sent.
  defp push_patch_event(socket, %{nodes: [], edges: [], remove: []}), do: socket

  defp push_patch_event(socket, patch),
    do: push_event(socket, "graph:patch", Map.take(patch, [:nodes, :edges, :remove]))

  defp apply_graph_options(socket, params) do
    depth = parse_depth(params["depth"], socket.assigns.depth)
    exclude = params["exclude"] || socket.assigns.exclude
    external = params["external"] == "true"
    group_depth = parse_group_depth(params["group_depth"])
    %{min_fan_in: min_in, min_fan_out: min_out, max_nodes: max_nodes} = socket.assigns

    socket =
      assign(socket,
        group_depth: group_depth,
        hidden_kinds: hidden_kinds(params["kinds"], socket.assigns),
        min_fan_in: parse_count(params["min_fan_in"], min_in),
        min_fan_out: parse_count(params["min_fan_out"], min_out),
        max_nodes: parse_max_nodes(params["max_nodes"], max_nodes)
      )

    %{depth: was_depth, exclude: was_exclude, external: was_external} = socket.assigns

    if {depth, exclude, external} != {was_depth, was_exclude, was_external} do
      socket |> assign(depth: depth, exclude: exclude, external: external) |> load_graph()
    else
      push_view(socket)
    end
  end

  defp parse_depth(value, current) do
    case Integer.parse(value || "") do
      {n, ""} when n >= 0 -> min(n, Panels.max_depth())
      _ -> current
    end
  end

  # The kinds offered are those of the loaded edges and those hidden.
  defp edge_kinds(edges, hidden),
    do: Enum.sort(Enum.uniq(GraphView.edge_kinds(edges) ++ MapSet.to_list(hidden)))

  # The form sends the checked kinds (and "" so an all-unchecked form still
  # sends the field); the others are hidden. Absent: unchanged.
  defp hidden_kinds(nil, assigns), do: assigns.hidden_kinds

  defp hidden_kinds(checked, assigns) when is_list(checked) do
    assigns.edges
    |> edge_kinds(assigns.hidden_kinds)
    |> Enum.reject(&(&1 in checked))
    |> MapSet.new()
  end

  defp hidden_kinds(_other, assigns), do: assigns.hidden_kinds

  defp parse_count(value, current) do
    case Integer.parse(value || "") do
      {n, ""} when n >= 0 -> n
      _ -> current
    end
  end

  # Empty: no cap.
  defp parse_max_nodes("", _current), do: nil

  defp parse_max_nodes(value, current) do
    case Integer.parse(value || "") do
      {n, ""} when n > 0 -> n
      _ -> current
    end
  end

  defp parse_group_depth(value) do
    case Integer.parse(value || "") do
      {n, ""} when n > 0 -> n
      _ -> nil
    end
  end

  defp select_module(socket, module) do
    case Remote.call(socket.assigns.worker, Panels, :module_details, [
           socket.assigns.project,
           module
         ]) do
      {:ok, details} -> socket |> assign(selected: module, details: {:ok, details}) |> push_view()
      error -> assign(socket, selected: module, details: error)
    end
  end

  # ---------------------------------------------------------------------------
  # Analyses
  # ---------------------------------------------------------------------------

  defp reset_analysis(socket),
    do: assign(socket, analysis_kind: nil, analysis: nil, unresolved: nil)

  # The supervision tree is parsed from the ASTs on each read: once per
  # graph, in the background.
  defp start_supervision(socket) do
    %{worker: worker, project: project} = socket.assigns

    socket
    |> assign(supervision: :loading)
    |> start_async(:supervision, fn ->
      {project, Remote.call(worker, Panels, :supervision, [project], @analysis_timeout)}
    end)
  end

  defp start_analysis(socket, kind) do
    %{worker: worker, project: project} = socket.assigns

    socket
    |> assign(analysis_kind: kind, analysis: :loading)
    |> start_async(:analysis, fn ->
      {project, Remote.call(worker, Panels, :analysis, [project, kind], @analysis_timeout)}
    end)
  end

  # Unresolved calls take seconds to compute: read once per graph, in the
  # background, and shown per module from this result.
  defp start_unresolved(socket) do
    %{worker: worker, project: project} = socket.assigns

    socket
    |> assign(unresolved: :loading)
    |> start_async(:unresolved, fn ->
      {project,
       Remote.call(worker, Panels, :analysis, [project, :undefined_calls], @analysis_timeout)}
    end)
  end

  defp push_overlay(socket) do
    ids =
      case socket.assigns do
        %{analysis: {:ok, %{modules: modules}}, view: %{} = view} ->
          GraphView.drawn_ids(view, modules)

        _ ->
          []
      end

    push_event(socket, "graph:overlay", %{ids: ids})
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp schedule_status, do: Process.send_after(self(), :refresh_status, @status_every_ms)

  defp ui_path(project, nil), do: "/ui?" <> URI.encode_query(%{"project" => project})

  defp ui_path(project, focus),
    do: "/ui?" <> URI.encode_query(%{"project" => project, "focus" => focus})

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value
end
