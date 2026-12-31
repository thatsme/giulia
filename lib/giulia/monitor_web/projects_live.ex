defmodule Giulia.MonitorWeb.ProjectsLive do
  @moduledoc """
  The projects page of the monitor interface (`/ui/projects`): the GitHub
  repositories the worker clones, updates and scans itself
  (`Giulia.Projects.Sources`), with their state, and the actions add, update
  now, change token, pause, resume and remove; and the names of the access tokens for private
  repositories, which can be stored, replaced and deleted. Below them, whether
  the worker manages projects or not, the number of known vulnerabilities of
  every project it knows (`Giulia.Monitor.Panels.vulnerabilities/0`).

  A token typed into the page is wrapped (`Giulia.Projects.Token`) as soon as
  it arrives, passed to the worker and forgotten: it is never part of the
  page's state, and the field is replaced by an empty one.

  The list can be saved to a file and loaded from one, without the tokens. A
  file is first shown as what it would add, and loaded when that is confirmed.

  Every rule is the worker's: the page calls the functions behind the REST
  API (`Giulia.MonitorWeb.Remote`) and shows their answer. When the worker
  does not manage projects the page says so and offers no action. Calls run
  in the background. The list is read again on the worker's notices
  (`Giulia.Monitor.Notices`) and every 10 s, should one be missed; the
  vulnerabilities when a graph is ready and one minute after each answer.
  """

  use Phoenix.LiveView

  alias Giulia.Monitor.{Notices, Panels}
  alias Giulia.MonitorWeb.{PanelComponents, Remote}
  alias Giulia.MonitorWeb.ProjectsComponents
  alias Giulia.Projects.{Sources, Token}

  @refresh_ms 10_000
  @vulnerabilities_ms 60_000
  @action_timeout 150_000
  @max_list_bytes 1_000_000
  @empty_draft %{"name" => "", "url" => "", "branch" => "", "credential" => ""}

  @impl true
  def mount(_params, _session, socket) do
    worker = Remote.worker()

    socket =
      assign(socket,
        worker: worker,
        projects: [],
        project: nil,
        error: nil,
        off: nil,
        sources: nil,
        credentials: [],
        vulnerabilities: nil,
        token_field: 0,
        draft: @empty_draft,
        removing: nil,
        loading: nil,
        message: nil
      )
      |> allow_upload(:list,
        accept: ~w(.json),
        max_entries: 1,
        max_file_size: @max_list_bytes,
        auto_upload: true,
        progress: &uploaded/3
      )

    if connected?(socket) do
      Notices.subscribe_sources(worker)
      Notices.subscribe_graph(worker)
      schedule_refresh()
      {:ok, socket |> read() |> read_vulnerabilities()}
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
    <PanelComponents.header
      page={:projects}
      projects={@projects}
      project={@project}
      worker={@worker}
      error={@error}
    />
    <main class="single">
      <p :if={!@sources and !@off and !@error and !@message} class="muted">Reading…</p>
      <section :if={@off} id="projects-off" class="panel plain">
        <h2>Projects from GitHub are off</h2>
        <p>
          This worker analyses the folders it is given and changes none of them.
          To let it clone and update projects itself, set
          <code>GIULIA_MANAGED_PROJECTS=true</code> in its environment. Leave it off
          where the projects folder is a developer's own source tree.
        </p>
      </section>
      <p :if={@message} id="projects-message" class={elem(@message, 0)}>{elem(@message, 1)}</p>
      <ProjectsComponents.add_form :if={@sources} draft={@draft} credentials={@credentials} />
      <ProjectsComponents.source_table
        :if={@sources}
        sources={@sources}
        credentials={@credentials}
        removing={@removing}
      />
      <ProjectsComponents.transfer_panel
        :if={@sources}
        sources={@sources}
        upload={@uploads.list}
        loading={@loading}
      />
      <ProjectsComponents.token_panel
        :if={@sources}
        sources={@sources}
        credentials={@credentials}
        field={@token_field}
      />
      <ProjectsComponents.vulnerability_table lines={@vulnerabilities} />
    </main>
    """
  end

  # ---------------------------------------------------------------------------
  # Events
  # ---------------------------------------------------------------------------

  @impl true
  def handle_event("project", %{"project" => project}, socket) do
    {:noreply,
     push_patch(socket, to: "/ui/projects?" <> URI.encode_query(%{"project" => project}))}
  end

  def handle_event("draft", params, socket), do: {:noreply, assign(socket, draft: draft(params))}

  def handle_event("add", params, socket) do
    draft = draft(params)
    name = String.trim(draft["name"])

    fields = %{
      "url" => String.trim(draft["url"]),
      "branch" => optional(draft["branch"]),
      "credential" => optional(draft["credential"])
    }

    # The API replaces the entry of a name already listed. A form that says
    # "add" must not.
    if Enum.any?(socket.assigns.sources || [], &(&1.name == name)),
      do: {:noreply, assign(socket, message: {"error", "#{name} is already listed"})},
      else: {:noreply, socket |> assign(draft: draft) |> act(:add, name, :put, [name, fields])}
  end

  def handle_event("update", %{"name" => name}, socket),
    do: {:noreply, act(socket, :update, name, :update, [name])}

  def handle_event("pause", %{"name" => name}, socket),
    do: {:noreply, act(socket, :pause, name, :pause, [name])}

  def handle_event("resume", %{"name" => name}, socket),
    do: {:noreply, act(socket, :resume, name, :resume, [name])}

  # The entry is replaced whole, so it is sent as listed but for the token.
  def handle_event("credential", %{"name" => name, "credential" => credential}, socket) do
    case Enum.find(socket.assigns.sources || [], &(&1.name == name)) do
      nil ->
        {:noreply, socket}

      source ->
        fields = %{
          "url" => source.url,
          "branch" => source.branch,
          "credential" => optional(credential)
        }

        {:noreply, act(socket, :credential, name, :put, [name, fields])}
    end
  end

  def handle_event("store_token", params, socket) do
    socket = assign(socket, token_field: socket.assigns.token_field + 1)
    name = params["name"]

    case Token.new(params["token"]) do
      {:ok, token} -> {:noreply, act(socket, :token, name, :put_credential, [name, token])}
      {:error, {_, message}} -> {:noreply, assign(socket, message: {"error", message})}
    end
  end

  def handle_event("delete_token", %{"name" => name}, socket),
    do: {:noreply, act(socket, :delete_token, name, :delete_credential, [name])}

  def handle_event("ask_remove", %{"name" => name}, socket),
    do: {:noreply, assign(socket, removing: name)}

  def handle_event("cancel_remove", _params, socket),
    do: {:noreply, assign(socket, removing: nil)}

  def handle_event("remove", _params, %{assigns: %{removing: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("remove", params, socket) do
    name = socket.assigns.removing
    delete_files? = params["delete_files"] == "true"

    {:noreply,
     socket |> assign(removing: nil) |> act(:remove, name, :remove, [name, delete_files?])}
  end

  # The form of the file field needs an event; the upload itself starts alone.
  def handle_event("choose_list", _params, socket), do: {:noreply, socket}

  def handle_event("load", _params, %{assigns: %{loading: %{done?: false} = loading}} = socket),
    do: {:noreply, load(socket, loading.saved, false)}

  def handle_event("load", _params, socket), do: {:noreply, socket}

  def handle_event("close_load", _params, socket), do: {:noreply, assign(socket, loading: nil)}

  defp uploaded(:list, %{done?: false}, socket), do: {:noreply, socket}

  defp uploaded(:list, entry, socket) do
    text = consume_uploaded_entry(socket, entry, fn %{path: path} -> {:ok, File.read!(path)} end)

    case Jason.decode(text) do
      {:ok, saved} ->
        {:noreply, load(socket, saved, true)}

      {:error, _} ->
        {:noreply,
         assign(socket, loading: nil, message: {"error", "#{entry.client_name}: not a JSON file"})}
    end
  end

  defp optional(text) do
    case String.trim(text) do
      "" -> nil
      text -> text
    end
  end

  defp draft(params), do: Map.merge(@empty_draft, Map.take(params, Map.keys(@empty_draft)))

  # ---------------------------------------------------------------------------
  # Calls to the worker
  # ---------------------------------------------------------------------------

  defp act(socket, action, name, fun, args) do
    worker = socket.assigns.worker

    socket
    |> assign(message: {"muted", "#{name}: working…"})
    |> start_async({action, name}, fn ->
      Remote.call(worker, Sources, fun, args, @action_timeout)
    end)
  end

  defp load(socket, saved, dry_run?) do
    worker = socket.assigns.worker

    socket
    |> assign(loading: nil, message: {"muted", "saved list: working…"})
    |> start_async(:load, fn ->
      {saved, dry_run?, Remote.call(worker, Sources, :load, [saved, dry_run?], @action_timeout)}
    end)
  end

  defp read(socket) do
    worker = socket.assigns.worker

    start_async(socket, :read, fn ->
      {Remote.call(worker, Sources, :list, []), Remote.call(worker, Sources, :credentials, []),
       Remote.call(worker, Panels, :projects, [])}
    end)
  end

  defp read_vulnerabilities(socket) do
    worker = socket.assigns.worker

    start_async(socket, :vulnerabilities, fn ->
      Remote.call(worker, Panels, :vulnerabilities, [])
    end)
  end

  defp schedule_refresh, do: Process.send_after(self(), :refresh, @refresh_ms)

  @impl true
  def handle_info(:refresh, socket) do
    schedule_refresh()
    {:noreply, read(socket)}
  end

  def handle_info(:sources_changed, socket), do: {:noreply, read(socket)}
  def handle_info(:vulnerabilities, socket), do: {:noreply, read_vulnerabilities(socket)}

  def handle_info({:graph_ready, _project}, socket),
    do: {:noreply, socket |> read() |> read_vulnerabilities()}

  @impl true
  def handle_async(:read, {:ok, {sources, credentials, projects}}, socket) do
    socket = if is_list(projects), do: assign(socket, projects: projects), else: socket
    {:noreply, socket |> show(sources) |> show_credentials(credentials)}
  end

  def handle_async(:read, {:exit, reason}, socket),
    do: {:noreply, assign(socket, error: {:error, {:worker_unreachable, reason}})}

  # The last answer would look like a present one, so it does not stay.
  def handle_async(:vulnerabilities, result, socket) do
    Process.send_after(self(), :vulnerabilities, @vulnerabilities_ms)

    case result do
      {:ok, lines} when is_list(lines) -> {:noreply, assign(socket, vulnerabilities: lines)}
      _failure -> {:noreply, assign(socket, vulnerabilities: :unread)}
    end
  end

  def handle_async(:load, {:ok, {saved, dry_run?, {:ok, report}}}, socket) do
    loading = %{saved: saved, report: report, done?: not dry_run?}
    {:noreply, socket |> assign(loading: loading, message: nil) |> read()}
  end

  def handle_async(:load, {:ok, {_saved, _dry_run?, error}}, socket),
    do: {:noreply, report(socket, :load, "saved list", error)}

  def handle_async(:load, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, message: {"error", "saved list: the worker did not answer"})}

  def handle_async({action, name}, {:ok, result}, socket),
    do: {:noreply, socket |> report(action, name, result) |> read()}

  def handle_async({_action, name}, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, message: {"error", "#{name}: the worker did not answer"})}

  defp show(socket, {:ok, sources}),
    do: assign(socket, sources: sources, off: nil, error: nil)

  defp show(socket, {:error, {:disabled, message}}),
    do: assign(socket, sources: nil, off: message, error: nil)

  defp show(socket, {:error, {:worker_unreachable, _}} = error), do: assign(socket, error: error)

  # The list on the worker cannot be read.
  defp show(socket, {:error, {_kind, message}}),
    do: assign(socket, sources: nil, off: nil, message: {"error", message})

  defp show_credentials(socket, {:ok, credentials}), do: assign(socket, credentials: credentials)

  # The token file cannot be read. The other errors are those of the list.
  defp show_credentials(socket, {:error, {:io, message}}),
    do: assign(socket, message: {"error", message})

  defp show_credentials(socket, _error), do: socket

  defp report(socket, _action, name, {:error, {:worker_unreachable, _}}),
    do: assign(socket, message: {"error", "#{name}: the worker did not answer"})

  defp report(socket, _action, name, {:error, {_kind, message}}),
    do: assign(socket, message: {"error", "#{name}: #{message}"})

  defp report(socket, :add, name, _ok),
    do: assign(socket, message: {"ok", "#{name} added"}, draft: @empty_draft)

  defp report(socket, :update, name, _ok),
    do: assign(socket, message: {"ok", "#{name}: update started"})

  defp report(socket, :pause, name, _ok),
    do: assign(socket, message: {"ok", "#{name} paused, its files deleted"})

  defp report(socket, :resume, name, _ok),
    do: assign(socket, message: {"ok", "#{name}: resumed"})

  defp report(socket, :credential, name, _ok),
    do: assign(socket, message: {"ok", "#{name}: token changed"})

  defp report(socket, :token, name, _ok),
    do: assign(socket, message: {"ok", "token #{name} stored"})

  defp report(socket, :delete_token, name, _ok),
    do: assign(socket, message: {"ok", "token #{name} deleted"})

  defp report(socket, :remove, name, _ok),
    do: assign(socket, message: {"ok", "#{name} removed"})
end
