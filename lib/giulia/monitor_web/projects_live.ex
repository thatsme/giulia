defmodule Giulia.MonitorWeb.ProjectsLive do
  @moduledoc """
  The projects page of the monitor interface (`/ui/projects`): the GitHub
  repositories the worker clones, updates and scans itself
  (`Giulia.Projects.Sources`), with their state, and the actions add, update
  now and remove.

  Every rule is the worker's: the page calls the functions behind the REST
  API (`Giulia.MonitorWeb.Remote`) and shows their answer. When the worker
  does not manage projects the page says so and offers no action. Calls run
  in the background. The list is read again on the worker's notices
  (`Giulia.Monitor.Notices`) and every 10 s, should one be missed.
  """

  use Phoenix.LiveView

  alias Giulia.Monitor.{Notices, Panels}
  alias Giulia.MonitorWeb.{PanelComponents, Remote}
  alias Giulia.Projects.Sources

  @refresh_ms 10_000
  @action_timeout 150_000
  @empty_draft %{"name" => "", "url" => "", "branch" => ""}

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
        draft: @empty_draft,
        removing: nil,
        message: nil
      )

    if connected?(socket) do
      Notices.subscribe_sources(worker)
      Notices.subscribe_graph(worker)
      schedule_refresh()
      {:ok, read(socket)}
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
      <p :if={!@sources and !@off and !@error} class="muted">Reading…</p>
      <section :if={@off} id="projects-off" class="panel plain">
        <h2>Projects from GitHub are off</h2>
        <p>
          This worker analyses the folders it is given and changes none of them.
          To let it clone and update projects itself, set
          <code>GIULIA_MANAGED_PROJECTS=true</code> on a server. Leave it off on a
          workstation, where the projects folder is the developer's own source tree.
        </p>
      </section>
      <p :if={@message} id="projects-message" class={elem(@message, 0)}>{elem(@message, 1)}</p>
      <.add_form :if={@sources} draft={@draft} />
      <.source_table :if={@sources} sources={@sources} removing={@removing} />
    </main>
    """
  end

  attr(:draft, :map, required: true)

  defp add_form(assigns) do
    ~H"""
    <section id="panel-add" class="panel plain">
      <h2>Add a project</h2>
      <p class="warn">
        Adding a repository runs its code: the worker compiles it. Add only
        repositories you trust.
      </p>
      <p class="warn">
        Giulia has no login: whoever can open this page can add and remove projects
        and read their analysis.
      </p>
      <form id="add-form" phx-change="draft" phx-submit="add" class="row" autocomplete="off">
        <label>
          Repository
          <input
            type="text"
            name="url"
            value={@draft["url"]}
            size="44"
            required
            placeholder="https://github.com/owner/repository"
          />
        </label>
        <label>
          Folder name <input type="text" name="name" value={@draft["name"]} required />
        </label>
        <label>
          Branch
          <input type="text" name="branch" value={@draft["branch"]} placeholder="default branch" />
        </label>
        <button type="submit">Add</button>
      </form>
      <p class="muted">
        Clients name a project by its path, so the folder name must match the one used
        on the workstations, letter case included.
      </p>
    </section>
    """
  end

  attr(:sources, :list, required: true)
  attr(:removing, :string, default: nil)

  defp source_table(assigns) do
    ~H"""
    <section id="panel-projects" class="panel plain projects">
      <h2>Projects</h2>
      <p :if={@sources == []} class="muted">No project yet.</p>
      <table :if={@sources != []} class="table">
        <tr>
          <th>Name</th>
          <th>Repository</th>
          <th>Branch</th>
          <th>Commit</th>
          <th>Last update</th>
          <th>Next update</th>
          <th>State</th>
          <th></th>
        </tr>
        <tr :for={s <- @sources} id={"source-" <> s.name}>
          <td>
            <.link navigate={"/ui?" <> URI.encode_query(%{"project" => s.path})}>{s.name}</.link>
          </td>
          <td><a href={s.url} target="_blank" rel="noreferrer">{repository(s.url)}</a></td>
          <td>{s.branch || "default"}</td>
          <td title={s.commit}>{short(s.commit)}</td>
          <td>{time(s.last_update) || "never"}</td>
          <td>{time(s.next_update)}</td>
          <td class="state">
            <span class={state_class(s.state)}>{state_text(s.state)}</span>
            <div :if={s.error} class="error">{s.error}</div>
            <div :if={s.analysable == false} class="warn">
              Cloned, but cannot be analysed: it has none of {Enum.join(s.accepted_markers, ", ")}
            </div>
          </td>
          <td>
            <div :if={@removing != s.name} class="row">
              <button type="button" phx-click="update" phx-value-name={s.name}>Update now</button>
              <button type="button" phx-click="ask_remove" phx-value-name={s.name}>Remove</button>
            </div>
            <form :if={@removing == s.name} id="remove-form" phx-submit="remove">
              <p>Stop updating {s.name}?</p>
              <label>
                <input type="checkbox" name="delete_files" value="true" />
                also delete its files and its index
              </label>
              <div class="row">
                <button type="submit">Remove</button>
                <button type="button" phx-click="cancel_remove">Cancel</button>
              </div>
            </form>
          </td>
        </tr>
      </table>
    </section>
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
    branch = String.trim(draft["branch"])

    fields = %{
      "url" => String.trim(draft["url"]),
      "branch" => if(branch == "", do: nil, else: branch)
    }

    # The API replaces the entry of a name already listed. A form that says
    # "add" must not.
    if Enum.any?(socket.assigns.sources || [], &(&1.name == name)),
      do: {:noreply, assign(socket, message: {"error", "#{name} is already listed"})},
      else: {:noreply, socket |> assign(draft: draft) |> act(:add, name, :put, [name, fields])}
  end

  def handle_event("update", %{"name" => name}, socket),
    do: {:noreply, act(socket, :update, name, :update, [name])}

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

  defp read(socket) do
    worker = socket.assigns.worker

    start_async(socket, :read, fn ->
      {Remote.call(worker, Sources, :list, []), Remote.call(worker, Panels, :projects, [])}
    end)
  end

  defp schedule_refresh, do: Process.send_after(self(), :refresh, @refresh_ms)

  @impl true
  def handle_info(:refresh, socket) do
    schedule_refresh()
    {:noreply, read(socket)}
  end

  def handle_info(:sources_changed, socket), do: {:noreply, read(socket)}
  def handle_info({:graph_ready, _project}, socket), do: {:noreply, read(socket)}

  @impl true
  def handle_async(:read, {:ok, {sources, projects}}, socket) do
    socket = if is_list(projects), do: assign(socket, projects: projects), else: socket
    {:noreply, show(socket, sources)}
  end

  def handle_async(:read, {:exit, reason}, socket),
    do: {:noreply, assign(socket, error: {:error, {:worker_unreachable, reason}})}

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

  defp report(socket, _action, name, {:error, {:worker_unreachable, _}}),
    do: assign(socket, message: {"error", "#{name}: the worker did not answer"})

  defp report(socket, _action, name, {:error, {_kind, message}}),
    do: assign(socket, message: {"error", "#{name}: #{message}"})

  defp report(socket, :add, name, _ok),
    do: assign(socket, message: {"ok", "#{name} added"}, draft: @empty_draft)

  defp report(socket, :update, name, _ok),
    do: assign(socket, message: {"ok", "#{name}: update started"})

  defp report(socket, :remove, name, _ok),
    do: assign(socket, message: {"ok", "#{name} removed"})

  # ---------------------------------------------------------------------------
  # Text
  # ---------------------------------------------------------------------------

  defp repository(url),
    do:
      url |> String.replace_prefix("https://github.com/", "") |> String.replace_suffix(".git", "")

  defp short(nil), do: "–"
  defp short(commit), do: String.slice(commit, 0, 8)

  defp time(nil), do: nil
  defp time(at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M:%S UTC")

  defp state_text("up_to_date"), do: "up to date"
  defp state_text(state), do: state

  defp state_class("up_to_date"), do: "ok"
  defp state_class("failed"), do: "error"
  defp state_class(_state), do: "warn"
end
