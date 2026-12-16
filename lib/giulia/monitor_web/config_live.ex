defmodule Giulia.MonitorWeb.ConfigLive do
  @moduledoc """
  The configuration page of the monitor interface (`/ui/config`): the
  `priv/config/*.json` files, the shipped default or the local override in
  use for each, and an editor for one file (`?file=scoring.json`).

  The file is edited as a draft, in a form (`Giulia.Config.Form`, which
  changes only the edited values' text) or as JSON text; both show the
  same draft. Validate and save go to `Giulia.Config.Editor` on the
  worker, which writes the override; the change is then applied on the
  worker and on this node. For a file that shapes the index the page
  offers to rescan projects.
  """

  use Phoenix.LiveView

  alias Giulia.Config.{Editor, Form}
  alias Giulia.Monitor.Panels
  alias Giulia.MonitorWeb.{PanelComponents, Remote}

  @impl true
  def mount(_params, _session, socket) do
    worker = Remote.worker()

    {projects, error} =
      case Remote.call(worker, Panels, :projects, []) do
        projects when is_list(projects) -> {projects, nil}
        error -> {[], error}
      end

    {:ok,
     socket
     |> assign(worker: worker, projects: projects, project: nil, error: error)
     |> assign(file: nil, draft: nil, tab: :form, message: nil, rescan: nil)
     |> load_list()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    project = if params["project"] in [nil, ""], do: nil, else: params["project"]
    socket = assign(socket, project: project)

    case params["file"] do
      name when is_binary(name) and name != "" -> {:noreply, open_file(socket, name)}
      _ -> {:noreply, assign(socket, file: nil, draft: nil, message: nil, rescan: nil)}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <PanelComponents.header
      page={:config}
      projects={@projects}
      project={@project}
      worker={@worker}
      error={@error}
    />
    <main class="config">
      <section class="panel files">
        <h2>Configuration</h2>
        <ul class="file-list">
          <li :for={f <- @files} class={@file && @file.name == f.name && "current"}>
            <.link patch={path(@project, f.name)}>{f.name}</.link>
            <span class={"source #{f.source}"}>{source_label(f.source)}</span>
            <span class="muted">{effect_short(f.effect)}</span>
          </li>
        </ul>
      </section>
      <section :if={@file} class="panel editor">
        <h2>{@file.name}</h2>
        <p>
          In use: <strong>{source_label(@file.source)}</strong>
          <span :if={@draft != @file.text} class="warn">· unsaved changes</span>
          <span :if={@draft == @file.default_text and @file.source == :local} class="muted">
            · same as the default
          </span>
        </p>
        <p class="muted">{effect_long(@file.effect)}</p>
        <p :if={!@file.writable} class="warn">
          No override folder is configured (GIULIA_CONFIG_DIR): this file can be read, not saved.
        </p>
        <div class="row">
          <button type="button" class={@tab == :form && "current"} phx-click="tab" phx-value-tab="form">
            Form
          </button>
          <button type="button" class={@tab == :json && "current"} phx-click="tab" phx-value-tab="json">
            JSON
          </button>
          <span class="spacer"></span>
          <button type="button" phx-click="validate">Validate</button>
          <button type="button" phx-click="save" disabled={!@file.writable}>Save locally</button>
          <button type="button" phx-click="discard" disabled={@draft == @file.text}>
            Discard changes
          </button>
          <button
            :if={@file.source == :local}
            type="button"
            phx-click="reset"
            data-confirm="Remove the local version and use the default again?"
          >
            Back to default
          </button>
        </div>
        <p :if={@message} class={message_class(@message)}>{message_text(@message)}</p>
        <.rescan :if={@rescan} projects={@projects} rescan={@rescan} />
        <.form_tab :if={@tab == :form} draft={@draft} />
        <form :if={@tab == :json} id="json-form" phx-change="json">
          <textarea name="text" class="json" rows="30" phx-debounce="400">{@draft}</textarea>
        </form>
      </section>
      <p :if={!@file and @message} class="error">{message_text(@message)}</p>
      <p :if={!@file and !@message} class="hint">Choose a file.</p>
    </main>
    """
  end

  attr(:draft, :string, required: true)

  defp form_tab(assigns) do
    assigns = assign(assigns, :fields, fields(assigns.draft))

    ~H"""
    <p :if={match?({:error, _}, @fields)} class="error">
      The text is not valid JSON ({elem(@fields, 1)}): correct it in the JSON tab.
    </p>
    <form :if={match?({:ok, _}, @fields)} id="config-form" phx-change="form" class="config-form">
      <div :for={f <- elem(@fields, 1)} class="field" style={"margin-left: #{f.depth * 16}px"}>
        <.field_input field={f} />
      </div>
    </form>
    """
  end

  attr(:field, :map, required: true)

  defp field_input(%{field: %{kind: :group}} = assigns) do
    ~H"""
    <h3>{@field.label}</h3>
    <p :if={@field.help} class="muted help">{@field.help}</p>
    """
  end

  defp field_input(%{field: %{kind: :boolean}} = assigns) do
    ~H"""
    <label>
      <input type="hidden" name={"values[#{@field.id}]"} value="false" />
      <input type="checkbox" name={"values[#{@field.id}]"} value="true" checked={@field.value} />
      {@field.label}
    </label>
    """
  end

  defp field_input(%{field: %{kind: :lines}} = assigns) do
    ~H"""
    <label class="stacked">
      {@field.label} <span class="muted">(one per line)</span>
      <textarea
        name={"values[#{@field.id}]"}
        rows={min(length(String.split(@field.value, "\n")) + 1, 12)}
        phx-debounce="400"
      >{@field.value}</textarea>
    </label>
    """
  end

  defp field_input(assigns) do
    ~H"""
    <label>
      {@field.label}
      <input type="text" name={"values[#{@field.id}]"} value={@field.value} phx-debounce="400" />
    </label>
    """
  end

  attr(:projects, :list, required: true)
  attr(:rescan, :any, required: true)

  defp rescan(assigns) do
    ~H"""
    <form id="rescan-form" phx-submit="rescan" class="rescan">
      <p>Projects keep their current index until scanned again. Rescan:</p>
      <label :for={p <- @projects}>
        <input type="checkbox" name="projects[]" value={p} checked /> {p}
      </label>
      <button type="submit">Rescan selected</button>
      <p :if={is_list(@rescan)} class="ok">Rescan started: {Enum.join(@rescan, ", ")}.</p>
    </form>
    """
  end

  # ---------------------------------------------------------------------------

  @impl true
  def handle_event("project", %{"project" => project}, socket) do
    {:noreply,
     push_patch(socket, to: path(project, socket.assigns.file && socket.assigns.file.name))}
  end

  def handle_event("tab", %{"tab" => tab}, socket) when tab in ["form", "json"] do
    {:noreply, assign(socket, tab: String.to_existing_atom(tab))}
  end

  def handle_event("json", %{"text" => text}, socket) do
    {:noreply, assign(socket, draft: String.replace(text, "\r\n", "\n"), message: nil)}
  end

  def handle_event("form", %{"values" => values}, socket) do
    case Form.put_values(socket.assigns.draft, values) do
      {:ok, draft} -> {:noreply, assign(socket, draft: draft, message: nil)}
      {:error, message} -> {:noreply, assign(socket, message: {:error, {:invalid, message}})}
    end
  end

  def handle_event("validate", _params, socket) do
    result = call(socket, :validate, [socket.assigns.file.name, socket.assigns.draft])
    {:noreply, assign(socket, message: if(result == :ok, do: :valid, else: result))}
  end

  def handle_event("save", _params, socket) do
    %{file: file, draft: draft} = socket.assigns

    case call(socket, :save, [file.name, draft]) do
      {:ok, effect} ->
        {:noreply, socket |> apply_everywhere(file.name, effect) |> open_file(file.name)}

      error ->
        {:noreply, assign(socket, message: error)}
    end
  end

  def handle_event("reset", _params, socket) do
    name = socket.assigns.file.name

    case call(socket, :reset, [name]) do
      {:ok, effect} -> {:noreply, socket |> apply_everywhere(name, effect) |> open_file(name)}
      error -> {:noreply, assign(socket, message: error)}
    end
  end

  def handle_event("discard", _params, socket) do
    {:noreply, assign(socket, draft: socket.assigns.file.text, message: nil)}
  end

  def handle_event("rescan", params, socket) do
    projects = Enum.filter(Map.get(params, "projects", []), &(&1 in socket.assigns.projects))
    call(socket, :rescan, [projects])
    {:noreply, assign(socket, rescan: projects)}
  end

  # The worker wrote the file; both nodes read it (same folder) and apply it.
  defp apply_everywhere(socket, name, effect) do
    results =
      for node <- Enum.uniq([socket.assigns.worker, node()]),
          do: Remote.call(node, Editor, :apply, [name])

    case Enum.find(results, &(not match?({:ok, _}, &1))) do
      nil ->
        socket
        |> assign(message: {:applied, effect}, rescan: if(effect == :rescan, do: :offered))
        |> load_list()

      error ->
        assign(socket, message: error)
    end
  end

  defp open_file(socket, name) do
    case call(socket, :read, [name]) do
      {:ok, file} ->
        keep = socket.assigns.file && socket.assigns.file.name == name

        socket
        |> assign(file: file, draft: file.text)
        |> assign(
          message: if(keep, do: socket.assigns.message),
          rescan: if(keep, do: socket.assigns.rescan)
        )

      error ->
        assign(socket, file: nil, draft: nil, message: error, rescan: nil)
    end
  end

  defp load_list(socket) do
    case call(socket, :list, []) do
      files when is_list(files) -> assign(socket, files: files)
      error -> assign(socket, files: [], error: error)
    end
  end

  defp call(socket, fun, args), do: Remote.call(socket.assigns.worker, Editor, fun, args)

  defp fields(nil), do: {:error, "no text"}
  defp fields(draft), do: Form.fields(draft)

  defp path(project, file) do
    query = Enum.reject([{"project", project}, {"file", file}], fn {_k, v} -> v in [nil, ""] end)
    if query == [], do: "/ui/config", else: "/ui/config?" <> URI.encode_query(query)
  end

  defp source_label(:local), do: "local version"
  defp source_label(:default), do: "default"

  defp effect_short(:read_at_request), do: "applies at once"
  defp effect_short(:metrics), do: "recomputes metrics"
  defp effect_short(:rescan), do: "needs a rescan"
  defp effect_short(:future_imports), do: "future imports"
  defp effect_short(:live_reindex), do: "applies at once"

  defp effect_long(:read_at_request),
    do: "A change applies at once: answers use the new values from the next request."

  defp effect_long(:metrics),
    do:
      "A change applies at once: every project's metrics are recomputed in the background, " <>
        "and open graph pages update when they are ready."

  defp effect_long(:rescan),
    do:
      "These values shape the index itself: after a change, projects keep their current " <>
        "index until they are scanned again."

  defp effect_long(:future_imports),
    do: "A change applies to Credo and Dialyzer imports from now on."

  defp effect_long(:live_reindex),
    do: "A change applies at once: the live re-indexer uses the new settings."

  defp message_class(:valid), do: "ok"
  defp message_class({:applied, _}), do: "ok"
  defp message_class(_error), do: "error"

  defp message_text(:valid), do: "Valid: it can be saved."
  defp message_text({:applied, :rescan}), do: "Saved and applied. Rescan the projects to use it."
  defp message_text({:applied, _effect}), do: "Saved and applied."
  defp message_text({:error, {:invalid, message}}), do: "Not valid: " <> message
  defp message_text({:error, :no_override_dir}), do: "No override folder is configured."
  defp message_text({:error, {:io, message}}), do: message
  defp message_text({:error, {:unknown_file, name}}), do: "No configuration file named #{name}."
  defp message_text(other), do: PanelComponents.format_error(other)
end
