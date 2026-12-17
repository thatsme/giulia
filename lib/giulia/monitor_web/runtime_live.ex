defmodule Giulia.MonitorWeb.RuntimeLive do
  @moduledoc """
  The runtime page of the monitor interface (`/ui/runtime`): the worker's
  BEAM health (panel H), the burst profiles (I), and the monitor's
  connection and observation sessions (J).

  Unlike the other pages it reads this node, the monitor: its
  `Giulia.Runtime.Collector` samples the worker and keeps the trend and
  alerts, `Giulia.Runtime.Monitor` keeps the burst profiles, and
  `Giulia.Runtime.Observer` runs observations of another node and keeps
  the samples of the running one. The pulse and top processes are read
  from the worker with `Giulia.Runtime.Inspector`, and the finished
  observations from the worker's `Giulia.Runtime.IngestStore`. Everything
  is read again every 5 s, in the background.
  """

  use Phoenix.LiveView

  alias Giulia.Monitor.Panels
  alias Giulia.MonitorWeb.{PanelComponents, Remote, RuntimeComponents}
  alias Giulia.Runtime.{Collector, IngestStore, Inspector, Observer}

  @refresh_ms 5_000
  @metrics %{
    "reductions" => :reductions,
    "memory" => :memory,
    "message_queue" => :message_queue
  }
  @trends [:memory, :processes, :run_queue]

  @impl true
  def mount(_params, _session, socket) do
    worker = Remote.worker()

    projects =
      case Remote.call(worker, Panels, :projects, []) do
        projects when is_list(projects) -> projects
        _error -> []
      end

    socket =
      assign(socket,
        worker: worker,
        projects: projects,
        project: nil,
        metric: :reductions,
        runtime: nil,
        profile: nil,
        observation: nil,
        observe: nil
      )

    if connected?(socket) do
      schedule_refresh()
      {:ok, start_read(socket)}
    else
      {:ok, socket}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    project = if params["project"] in [nil, ""], do: nil, else: params["project"]
    {:noreply, assign(socket, project: project)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <PanelComponents.header page={:runtime} projects={@projects} project={@project} worker={@worker} />
    <main class="runtime-grid">
      <RuntimeComponents.health_panel runtime={@runtime} metric={@metric} worker={@worker} />
      <RuntimeComponents.profiles_panel runtime={@runtime} profile={@profile} />
      <RuntimeComponents.connection_panel
        runtime={@runtime}
        observe={@observe}
        observation={@observation}
      />
    </main>
    """
  end

  # ---------------------------------------------------------------------------
  # Events
  # ---------------------------------------------------------------------------

  @impl true
  def handle_event("project", %{"project" => project}, socket) do
    {:noreply,
     push_patch(socket, to: "/ui/runtime?" <> URI.encode_query(%{"project" => project}))}
  end

  def handle_event("metric", %{"metric" => metric}, socket) do
    case Map.fetch(@metrics, metric) do
      {:ok, metric} -> {:noreply, socket |> assign(metric: metric) |> start_read()}
      :error -> {:noreply, socket}
    end
  end

  # A second click on the open profile closes it.
  def handle_event("profile", %{"id" => id}, socket) do
    {:noreply, assign(socket, profile: if(socket.assigns.profile == id, do: nil, else: id))}
  end

  def handle_event("observation", %{"id" => id}, socket) do
    {:noreply,
     assign(socket, observation: if(socket.assigns.observation == id, do: nil, else: id))}
  end

  def handle_event("observe_start", params, socket) do
    case observe_params(params) do
      {:ok, params} ->
        {:noreply,
         socket
         |> assign(observe: :working)
         |> start_async(:observe, fn -> Observer.start_observing(params) end)}

      {:error, message} ->
        {:noreply, assign(socket, observe: {:error, %{error: message}})}
    end
  end

  def handle_event("observe_stop", _params, socket) do
    {:noreply,
     socket
     |> assign(observe: :working)
     |> start_async(:observe, fn -> Observer.stop_observing(%{}) end)}
  end

  # The node is required; the cookie is optional; the interval, in ms, at
  # least 100.
  defp observe_params(params) do
    node = String.trim(params["node"] || "")
    cookie = String.trim(params["cookie"] || "")

    with :ok <- if(node == "", do: {:error, "A node name is required."}, else: :ok),
         {:ok, interval} <- parse_interval(params["interval_ms"]) do
      {:ok,
       %{
         "node" => node,
         "cookie" => if(cookie == "", do: nil, else: cookie),
         "interval_ms" => interval
       }}
    end
  end

  defp parse_interval(value) do
    case Integer.parse(value || "") do
      {n, ""} when n >= 100 -> {:ok, n}
      _ -> {:error, "The interval is a whole number of milliseconds, at least 100."}
    end
  end

  # ---------------------------------------------------------------------------
  # Reads
  # ---------------------------------------------------------------------------

  @impl true
  def handle_info(:refresh, socket) do
    schedule_refresh()
    {:noreply, start_read(socket)}
  end

  @impl true
  def handle_async(:runtime, {:ok, runtime}, socket),
    do: {:noreply, assign(socket, runtime: runtime)}

  def handle_async(:runtime, {:exit, reason}, socket),
    do: {:noreply, assign(socket, runtime: {:error, {:runtime_read_failed, reason}})}

  def handle_async(:observe, {:ok, result}, socket),
    do: {:noreply, socket |> assign(observe: result) |> start_read()}

  def handle_async(:observe, {:exit, reason}, socket),
    do: {:noreply, assign(socket, observe: {:error, %{error: inspect(reason)}})}

  defp schedule_refresh, do: Process.send_after(self(), :refresh, @refresh_ms)

  defp start_read(socket) do
    %{worker: worker, metric: metric} = socket.assigns
    start_async(socket, :runtime, fn -> read(worker, metric) end)
  end

  defp read(worker, metric) do
    monitor = Giulia.Runtime.Monitor.status()

    %{
      pulse: Inspector.pulse(worker),
      top: Inspector.top_processes(worker, metric),
      alerts: Collector.alerts(worker),
      trends: Map.new(@trends, &{&1, Collector.trend(worker, &1)}),
      monitor: monitor,
      observation: Observer.observation_status(),
      samples: Observer.recent_samples(),
      observations: Remote.call(worker, IngestStore, :list_observations, []),
      profiles: profiles(monitor)
    }
  end

  # Profiles are kept by the burst monitor, which runs on the monitor node
  # only.
  defp profiles(%{phase: :not_running}), do: []
  defp profiles(_monitor), do: Giulia.Runtime.Monitor.list_profiles(limit: 20)
end
