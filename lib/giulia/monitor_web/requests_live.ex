defmodule Giulia.MonitorWeb.RequestsLive do
  @moduledoc """
  The request feed of the monitor interface (`/ui/requests`): the worker's
  recorded events, newest first, filtered by project and by path prefixes.

  It starts from the worker's `Giulia.Monitor.Store` history and follows
  the worker's event notices (`Giulia.Monitor.Notices`). `?project=`
  selects the project, as on the graph page.
  """

  use Phoenix.LiveView

  alias Giulia.Monitor.{Notices, Panels}
  alias Giulia.MonitorWeb.{PanelComponents, Remote}

  @event_limit 200

  @impl true
  def mount(_params, _session, socket) do
    worker = Remote.worker()
    if connected?(socket), do: Notices.subscribe_events(worker)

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
       only_project: true,
       hidden: ""
     )
     |> stream_configure(:events, dom_id: &"ev-#{&1.id}")
     |> stream(:events, [])}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    project = if params["project"] in [nil, ""], do: nil, else: params["project"]
    {:noreply, socket |> assign(project: project) |> load_events()}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <PanelComponents.header
      page={:requests}
      projects={@projects}
      project={@project}
      worker={@worker}
      error={@error}
    />
    <main class="single">
      <PanelComponents.events_panel
        events={@streams.events}
        only_project={@only_project}
        hidden={@hidden}
      />
    </main>
    """
  end

  @impl true
  def handle_event("project", %{"project" => project}, socket) do
    {:noreply,
     push_patch(socket, to: "/ui/requests?" <> URI.encode_query(%{"project" => project}))}
  end

  def handle_event("events_filter", params, socket) do
    {:noreply,
     socket
     |> assign(only_project: params["only_project"] == "true", hidden: params["hidden"] || "")
     |> load_events()}
  end

  @impl true
  def handle_info({:monitor_event, event}, socket) do
    if visible?(event, socket.assigns) do
      {:noreply, stream_insert(socket, :events, row(event), at: 0, limit: @event_limit)}
    else
      {:noreply, socket}
    end
  end

  defp load_events(socket) do
    case Remote.call(socket.assigns.worker, Giulia.Monitor.Store, :history, []) do
      events when is_list(events) ->
        rows =
          events
          |> Enum.filter(&visible?(&1, socket.assigns))
          |> Enum.reverse()
          |> Enum.map(&row/1)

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
      not assigns.only_project or assigns.project == nil or
        Map.get(meta, :project) == assigns.project

    project_ok and
      not Enum.any?(Remote.split_list(assigns.hidden), &String.starts_with?(path, &1))
  end

  defp row(event) do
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
end
