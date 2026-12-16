defmodule Giulia.MonitorWeb.MonitorLive do
  @moduledoc """
  The monitor interface (`/ui`): project status (panel A), the request
  feed (B), the graph canvas (D), module details (E) and analysis lists
  (F) for one project of the worker.

  Data comes from `Giulia.Monitor.Panels` on the worker node, called with
  `:erpc` (the local node when the daemon runs standalone). The page
  follows the worker's notices (`Giulia.Monitor.Notices`): after a graph
  is published for the project shown, status, graph and analysis are
  read again and only the difference is pushed to the canvas.

  The URL carries the project and the focus module
  (`/ui?project=/projects/App&focus=App.Repo`).

  Per viewer the server keeps the modules and edges loaded for the canvas
  and what the browser was sent (`sent`, element id => data); the graph
  itself stays on the worker.
  """

  use Phoenix.LiveView

  require Logger

  alias Giulia.Monitor.{Notices, Panels}
  alias Giulia.MonitorWeb.{GraphView, PanelComponents}

  # A page opened right after a rebuild may find the worker computing the
  # metrics it reads (tens of seconds on a large project under load).
  @timeout 60_000
  @analysis_timeout 120_000
  @status_every_ms 10_000
  @event_limit 100
  @default_exclude "test/"
  @analysis_kinds Map.new(Panels.analyses(), &{Atom.to_string(&1), &1})

  @impl true
  def mount(_params, _session, socket) do
    worker = Giulia.Runtime.AutoConnect.target_node() || node()

    if connected?(socket) do
      Notices.subscribe_graph(worker)
      Notices.subscribe_events(worker)
      schedule_status()
    end

    {projects, error} =
      case remote(worker, Panels, :projects, []) do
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
       events_only_project: true,
       events_hidden: "",
       sent: %{},
       ready_at: nil
     )
     |> reset_graph(nil)
     |> reset_analysis()
     |> stream_configure(:events, dom_id: &"ev-#{&1.id}")
     |> stream(:events, [])}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    project = blank_to_nil(params["project"])
    focus = blank_to_nil(params["focus"])

    cond do
      project == nil ->
        {:noreply, socket |> assign(project: nil) |> reset_graph(nil) |> reset_analysis()}

      project != socket.assigns.project ->
        {:noreply, open_project(socket, project, focus)}

      focus != nil and focus != socket.assigns.focus ->
        {:noreply, socket |> reset_graph(focus) |> load_graph() |> show_focus()}

      true ->
        {:noreply, socket}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <PanelComponents.header
      projects={@projects}
      project={@project}
      worker={@worker}
      error={if(@project, do: nil, else: @error)}
    />
    <main :if={@project} class="grid">
      <PanelComponents.status_panel status={@status} />
      <PanelComponents.graph_panel
        focus={@focus}
        depth={@depth}
        max_depth={Panels.max_depth()}
        exclude={@exclude}
        external={@external}
        group_depth={@group_depth}
        modules={@modules}
        error={@error}
        ready_at={@ready_at}
      />
      <PanelComponents.details_panel details={@details} unresolved={@unresolved} />
      <PanelComponents.analysis_panel
        kinds={Panels.analyses()}
        kind={@analysis_kind}
        analysis={@analysis}
      />
      <PanelComponents.events_panel
        events={@streams.events}
        only_project={@events_only_project}
        hidden={@events_hidden}
      />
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

  def handle_event("events_filter", params, socket) do
    {:noreply,
     socket
     |> assign(
       events_only_project: params["only_project"] == "true",
       events_hidden: params["hidden"] || ""
     )
     |> load_events()}
  end

  # ---------------------------------------------------------------------------
  # Notices, timers and background reads
  # ---------------------------------------------------------------------------

  @impl true
  def handle_info({:graph_ready, project}, %{assigns: %{project: project}} = socket) do
    socket =
      socket
      |> assign(error: nil, ready_at: DateTime.utc_now())
      |> load_status()
      |> load_modules()
      |> choose_focus()
      |> load_graph()
      |> start_unresolved()

    case socket.assigns.analysis_kind do
      nil -> {:noreply, socket}
      kind -> {:noreply, start_analysis(socket, kind)}
    end
  end

  def handle_info({:graph_ready, _other_project}, socket), do: {:noreply, socket}

  def handle_info({:monitor_event, event}, socket) do
    if visible?(event, socket.assigns) do
      {:noreply, stream_insert(socket, :events, event_row(event), at: 0, limit: @event_limit)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(:refresh_status, socket) do
    schedule_status()
    {:noreply, if(socket.assigns.project, do: load_status(socket), else: socket)}
  end

  @impl true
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

  def handle_async(:unresolved, {:exit, reason}, socket) do
    {:noreply, assign(socket, unresolved: {:error, {:analysis_crashed, reason}})}
  end

  # ---------------------------------------------------------------------------
  # Project
  # ---------------------------------------------------------------------------

  defp open_project(socket, project, focus) do
    socket =
      socket
      |> assign(project: project, error: nil, ready_at: nil)
      |> reset_analysis()
      |> load_status()
      |> load_modules()
      |> load_events()
      |> start_unresolved()

    socket
    |> reset_graph(focus || default_focus(socket.assigns))
    |> load_graph()
    |> show_focus()
  end

  # The focus module is also shown in the Module panel, once it is drawn.
  defp show_focus(%{assigns: %{focus: focus, error: nil}} = socket) when is_binary(focus),
    do: select_module(socket, focus)

  defp show_focus(socket), do: socket

  defp load_status(socket) do
    case remote(socket.assigns.worker, Panels, :status, [socket.assigns.project]) do
      {:ok, status} -> assign(socket, status: status)
      error -> assign(socket, status: nil, error: error)
    end
  end

  defp load_modules(socket) do
    case remote(socket.assigns.worker, Panels, :modules, [socket.assigns.project]) do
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
    remote(socket.assigns.worker, Panels, :neighbourhood, [
      socket.assigns.project,
      module,
      [
        depth: depth,
        exclude: prefixes(socket.assigns.exclude),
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
        keep: MapSet.new(Enum.reject([focus, selected], &is_nil/1))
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

    socket = assign(socket, group_depth: group_depth)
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

  defp parse_group_depth(value) do
    case Integer.parse(value || "") do
      {n, ""} when n > 0 -> n
      _ -> nil
    end
  end

  defp prefixes(text) do
    text
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp select_module(socket, module) do
    case remote(socket.assigns.worker, Panels, :module_details, [socket.assigns.project, module]) do
      {:ok, details} -> socket |> assign(selected: module, details: {:ok, details}) |> push_view()
      error -> assign(socket, selected: module, details: error)
    end
  end

  # ---------------------------------------------------------------------------
  # Analyses
  # ---------------------------------------------------------------------------

  defp reset_analysis(socket),
    do: assign(socket, analysis_kind: nil, analysis: nil, unresolved: nil)

  defp start_analysis(socket, kind) do
    %{worker: worker, project: project} = socket.assigns

    socket
    |> assign(analysis_kind: kind, analysis: :loading)
    |> start_async(:analysis, fn ->
      {project, remote(worker, Panels, :analysis, [project, kind], @analysis_timeout)}
    end)
  end

  # Unresolved calls take seconds to compute: read once per graph, in the
  # background, and shown per module from this result.
  defp start_unresolved(socket) do
    %{worker: worker, project: project} = socket.assigns

    socket
    |> assign(unresolved: :loading)
    |> start_async(:unresolved, fn ->
      {project, remote(worker, Panels, :analysis, [project, :undefined_calls], @analysis_timeout)}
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
  # Request feed
  # ---------------------------------------------------------------------------

  defp load_events(socket) do
    case remote(socket.assigns.worker, Giulia.Monitor.Store, :history, []) do
      events when is_list(events) ->
        rows =
          events
          |> Enum.filter(&visible?(&1, socket.assigns))
          |> Enum.reverse()
          |> Enum.map(&event_row/1)

        stream(socket, :events, rows, reset: true)

      error ->
        assign(socket, error: error)
    end
  end

  # The store takes any term; the feed shows events (maps) only.
  defp visible?(event, _assigns) when not is_map(event), do: false

  defp visible?(event, assigns) do
    meta = Map.get(event, :metadata, %{})
    path = Map.get(meta, :path, "")

    project_ok =
      not assigns.events_only_project or assigns.project == nil or
        Map.get(meta, :project) == assigns.project

    project_ok and not Enum.any?(prefixes(assigns.events_hidden), &String.starts_with?(path, &1))
  end

  defp event_row(event) do
    meta = Map.get(event, :metadata, %{})

    %{
      id: System.unique_integer([:positive, :monotonic]),
      at: Map.get(event, :timestamp),
      event: Map.get(event, :event),
      method: Map.get(meta, :method),
      path: Map.get(meta, :path),
      status: Map.get(meta, :status),
      duration_ms: get_in(event, [:measurements, :duration_ms]),
      body: Map.get(meta, :resp_body)
    }
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # A worker that cannot be reached answers as an error the panels show;
  # an exception raised by the remote function still crashes this page.
  defp remote(worker, module, fun, args, timeout \\ @timeout) do
    :erpc.call(worker, module, fun, args, timeout)
  catch
    :error, {:erpc, reason} ->
      Logger.warning("[MonitorLive] #{inspect(module)}.#{fun} on #{worker}: #{inspect(reason)}")
      {:error, {:worker_unreachable, reason}}
  end

  defp schedule_status, do: Process.send_after(self(), :refresh_status, @status_every_ms)

  defp ui_path(project, nil), do: "/ui?" <> URI.encode_query(%{"project" => project})

  defp ui_path(project, focus),
    do: "/ui?" <> URI.encode_query(%{"project" => project, "focus" => focus})

  defp blank_to_nil(value) when value in [nil, ""], do: nil
  defp blank_to_nil(value), do: value
end
