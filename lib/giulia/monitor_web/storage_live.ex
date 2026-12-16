defmodule Giulia.MonitorWeb.StorageLive do
  @moduledoc """
  The storage page of the monitor interface (`/ui/storage`, panel K):
  checks of a project's stores on the worker (the L2 Merkle tree, L1
  against L2, L1 against L3) and the compaction of its L2 cache, each on
  demand, through `Giulia.Monitor.Storage`. Each action runs in the
  background; its report is shown when it answers. Compaction asks for
  confirmation in the browser first.
  """

  use Phoenix.LiveView

  alias Giulia.Monitor.{Panels, Storage}
  alias Giulia.MonitorWeb.{PanelComponents, Remote}

  @timeout 300_000
  @checks Map.new(Storage.checks(), &{Atom.to_string(&1), &1})

  @impl true
  def mount(_params, _session, socket) do
    worker = Remote.worker()

    {projects, error} =
      case Remote.call(worker, Panels, :projects, []) do
        projects when is_list(projects) -> {projects, nil}
        error -> {[], error}
      end

    {:ok,
     assign(socket, worker: worker, projects: projects, project: nil, error: error, results: %{})}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    project = if params["project"] in [nil, ""], do: nil, else: params["project"]

    if project == socket.assigns.project,
      do: {:noreply, socket},
      else: {:noreply, assign(socket, project: project, results: %{})}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <PanelComponents.header
      page={:storage}
      projects={@projects}
      project={@project}
      worker={@worker}
      error={@error}
    />
    <main :if={@project} class="single">
      <PanelComponents.storage_panel results={@results} />
    </main>
    <p :if={!@project} class="hint">Choose a project.</p>
    """
  end

  @impl true
  def handle_event("project", %{"project" => project}, socket) do
    {:noreply,
     push_patch(socket, to: "/ui/storage?" <> URI.encode_query(%{"project" => project}))}
  end

  def handle_event("check", %{"check" => check}, socket) do
    case Map.fetch(@checks, check) do
      {:ok, check} -> {:noreply, run(socket, check, :check, [check])}
      :error -> {:noreply, socket}
    end
  end

  def handle_event("compact", params, socket) do
    {:noreply, run(socket, :compact, :compact, [params["prune_l3"] == "true"])}
  end

  # One action per key at a time: a second click while it runs replaces it.
  defp run(socket, key, fun, args) do
    %{worker: worker, project: project} = socket.assigns

    socket
    |> put_result(key, :running)
    |> start_async({:storage, key}, fn ->
      {project, Remote.call(worker, Storage, fun, [project | args], @timeout)}
    end)
  end

  @impl true
  def handle_async(
        {:storage, key},
        {:ok, {project, result}},
        %{assigns: %{project: project}} = socket
      ),
      do: {:noreply, put_result(socket, key, result)}

  def handle_async({:storage, _key}, {:ok, _stale}, socket), do: {:noreply, socket}

  def handle_async({:storage, key}, {:exit, reason}, socket),
    do: {:noreply, put_result(socket, key, {:error, {:storage_crashed, reason}})}

  defp put_result(socket, key, result),
    do: assign(socket, results: Map.put(socket.assigns.results, key, result))
end
