defmodule Giulia.MonitorWeb.ProjectsComponents do
  @moduledoc """
  Markup of the projects page (`Giulia.MonitorWeb.ProjectsLive`). The
  components render what the page holds; none reads anything itself, and none
  is ever given a token.
  """

  use Phoenix.Component

  alias Giulia.Projects.Sources

  @doc "The form that adds a project, with the warnings that belong to it."
  attr(:draft, :map, required: true)
  attr(:credentials, :list, required: true)

  @spec add_form(map()) :: Phoenix.LiveView.Rendered.t()
  def add_form(assigns) do
    ~H"""
    <section id="panel-add" class="panel plain">
      <h2>Add a project</h2>
      <p class="warn">
        Adding a repository runs its code: the worker compiles it. Add only
        repositories you trust.
      </p>
      <p class="warn">
        Giulia has no login: whoever can open this page can add and remove projects,
        replace tokens and read the analysis of private projects.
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
        <label>
          Token <.token_choice credentials={@credentials} selected={@draft["credential"]} />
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

  @doc "Every project source with its state and actions."
  attr(:sources, :list, required: true)
  attr(:credentials, :list, required: true)
  attr(:removing, :string, default: nil)

  @spec source_table(map()) :: Phoenix.LiveView.Rendered.t()
  def source_table(assigns) do
    ~H"""
    <section id="panel-projects" class="panel plain projects">
      <h2>Projects</h2>
      <p :if={@sources == []} class="muted">No project yet.</p>
      <table :if={@sources != []} class="table">
        <tr>
          <th>Name</th>
          <th>Repository</th>
          <th>Branch</th>
          <th>Token</th>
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
          <td>{branch(s)}</td>
          <td>
            <form id={"credential-" <> s.name} phx-change="credential">
              <input type="hidden" name="name" value={s.name} />
              <.token_choice credentials={@credentials} selected={s.credential} />
            </form>
          </td>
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
              <button :if={!s.paused} type="button" phx-click="update" phx-value-name={s.name}>
                Update now
              </button>
              <button
                :if={!s.paused}
                type="button"
                phx-click="pause"
                phx-value-name={s.name}
                data-confirm={"Delete the files, the index and the compiled code of #{s.name}? It stays in this list, and Resume clones and scans it again."}
              >
                Pause
              </button>
              <button :if={s.paused} type="button" phx-click="resume" phx-value-name={s.name}>
                Resume
              </button>
              <button type="button" phx-click="ask_remove" phx-value-name={s.name}>Remove</button>
            </div>
            <form :if={@removing == s.name} id="remove-form" phx-submit="remove">
              <p>Stop updating {s.name}?</p>
              <label>
                <input type="checkbox" name="delete_files" value="true" />
                also delete its files, its index and its compiled code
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

  @doc "Saving the list of projects to a file, and loading one."
  attr(:sources, :list, required: true)
  attr(:upload, :any, required: true)
  attr(:loading, :map, default: nil)

  @spec transfer_panel(map()) :: Phoenix.LiveView.Rendered.t()
  def transfer_panel(assigns) do
    ~H"""
    <section id="panel-transfer" class="panel plain projects">
      <h2>Save and load projects</h2>
      <p class="muted">
        The file holds each project's name, address, branch and token name. It holds no
        token: after a load, the tokens have to be stored again.
      </p>
      <p :if={@sources != []}>
        <a id="save-projects" href={saved_list(@sources)} download="giulia_projects.json">Save projects</a>
      </p>
      <form id="load-form" phx-change="choose_list" class="row">
        <label>Load projects from a file <.live_file_input upload={@upload} /></label>
      </form>
      <p :for={error <- upload_errors(@upload)} class="error">{upload_error(error)}</p>
      <%= for entry <- @upload.entries, error <- upload_errors(@upload, entry) do %>
        <p class="error">{entry.client_name}: {upload_error(error)}</p>
      <% end %>
      <div :if={@loading} id="load-report">
        <p class={if @loading.done?, do: "ok"}>
          {if @loading.done?, do: "Added", else: "Will be added"}: {names(@loading.report.added)}
        </p>
        <p :if={@loading.report.skipped != []} class="muted">
          Already listed, left as they are: {names(@loading.report.skipped)}
        </p>
        <p :for={r <- @loading.report.refused} class="error">
          {r.name || "An entry"}: {r.error}
        </p>
        <p :if={@loading.report.missing_tokens != []} class="warn">
          Tokens to store, by these names: {names(@loading.report.missing_tokens)}
        </p>
        <p :if={!@loading.done? and @loading.report.added != []} class="warn">
          Loading runs the code of these repositories: the worker compiles them.
        </p>
        <div class="row">
          <button
            :if={!@loading.done? and @loading.report.added != []}
            type="button"
            phx-click="load"
          >
            Load
          </button>
          <button type="button" phx-click="close_load">
            {if @loading.done?, do: "Close", else: "Cancel"}
          </button>
        </div>
      </div>
    </section>
    """
  end

  @doc "The stored tokens by name, those missing, and the form that stores one."
  attr(:sources, :list, required: true)
  attr(:credentials, :list, required: true)
  attr(:field, :integer, required: true)

  @spec token_panel(map()) :: Phoenix.LiveView.Rendered.t()
  def token_panel(assigns) do
    ~H"""
    <section id="panel-tokens" class="panel plain projects">
      <h2>Tokens for private repositories</h2>
      <p class="muted">
        Use a fine-grained GitHub token limited to the needed repositories, with
        <em>Contents: Read-only</em>. Such a token covers one owner, so repositories
        of two owners need two. A stored token is never shown again.
      </p>
      <p class="warn">
        This page is not encrypted unless a TLS proxy or an SSH tunnel is in front: a
        token typed here crosses the network readable. The code of every added project
        runs where the tokens are stored.
      </p>
      <form id="token-form" phx-submit="store_token" class="row" autocomplete="off">
        <label>Name <input type="text" name="name" required placeholder="team" /></label>
        <label>
          Token
          <input
            id={"token-field-#{@field}"}
            type="password"
            name="token"
            size="44"
            required
            autocomplete="new-password"
          />
        </label>
        <button type="submit">Store</button>
        <span class="muted">A name already stored gets the new token.</span>
      </form>
      <p :for={{name, users} <- missing_tokens(@sources, @credentials)} class="error">
        The token {name} is not stored; needed by {names(users)}
      </p>
      <table :if={@credentials != []} class="table">
        <tr>
          <th>Name</th>
          <th>Used by</th>
          <th>Last use</th>
          <th></th>
        </tr>
        <tr :for={c <- @credentials} id={"token-" <> c.name}>
          <td>{c.name}</td>
          <td class="state">{if c.projects == [], do: "no project", else: Enum.join(c.projects, ", ")}</td>
          <td>
            <span :if={!c.last_use} class="muted">not since the worker started</span>
            <span :if={c.last_use} class={use_class(c.last_use.result)}>
              {use_text(c.last_use.result)} · {time(c.last_use.at)}
            </span>
          </td>
          <td>
            <button
              type="button"
              phx-click="delete_token"
              phx-value-name={c.name}
              data-confirm={"Delete the token #{c.name}?"}
              disabled={c.projects != []}
            >
              Delete
            </button>
          </td>
        </tr>
      </table>
    </section>
    """
  end

  @doc """
  The known vulnerabilities of each project in one line. `lines` is `nil` before
  the first answer of the worker and `:unread` when it gave none.
  """
  attr(:lines, :any, required: true)

  @spec vulnerability_table(map()) :: Phoenix.LiveView.Rendered.t()
  def vulnerability_table(assigns) do
    ~H"""
    <section id="panel-vulnerabilities" class="panel plain projects">
      <h2>Known vulnerabilities of dependencies</h2>
      <p :if={@lines == nil} class="muted">Reading…</p>
      <p :if={@lines == :unread} class="error">Unknown: the worker did not answer.</p>
      <p :if={@lines == []} class="muted">No project yet.</p>
      <table :if={is_list(@lines) and @lines != []} class="table">
        <tr>
          <th>Project</th>
          <th>Locked packages</th>
        </tr>
        <tr :for={{path, summary} <- @lines}>
          <td>
            <.link navigate={"/ui?" <> URI.encode_query(%{"project" => path})}>{path}</.link>
          </td>
          <td class="state">
            <span class={vulnerability_class(summary)}>{summary.text}</span>
          </td>
        </tr>
      </table>
    </section>
    """
  end

  attr(:credentials, :list, required: true)
  attr(:selected, :string, default: nil)

  defp token_choice(assigns) do
    ~H"""
    <select name="credential">
      <option value="">none (public)</option>
      <option :for={c <- @credentials} value={c.name} selected={c.name == @selected}>
        {c.name}
      </option>
      <option :if={@selected && !stored?(@credentials, @selected)} value={@selected} selected>
        {@selected} (not stored)
      </option>
    </select>
    """
  end

  # ---------------------------------------------------------------------------
  # Text
  # ---------------------------------------------------------------------------

  defp saved_list(sources) do
    text = sources |> Sources.saved() |> Jason.encode!(pretty: true)
    "data:application/json;charset=utf-8," <> URI.encode(text, &URI.char_unreserved?/1)
  end

  defp missing_tokens(sources, credentials) do
    sources
    |> Enum.reject(&(&1.credential == nil or stored?(credentials, &1.credential)))
    |> Enum.group_by(& &1.credential, & &1.name)
    |> Enum.sort()
  end

  defp stored?(credentials, name), do: Enum.any?(credentials, &(&1.name == name))

  defp names([]), do: "none"
  defp names(names), do: Enum.join(names, ", ")

  defp upload_error(:too_large), do: "the file is larger than 1 MB"
  defp upload_error(:not_accepted), do: "choose a .json file"
  defp upload_error(:too_many_files), do: "choose one file"
  defp upload_error(_error), do: "the file could not be read"

  defp repository(url),
    do:
      url |> String.replace_prefix("https://github.com/", "") |> String.replace_suffix(".git", "")

  defp branch(%{branch: nil, followed_branch: nil}), do: "default"
  defp branch(%{branch: nil, followed_branch: name}), do: name <> " (default)"
  defp branch(%{branch: name}), do: name

  defp short(nil), do: "–"
  defp short(commit), do: String.slice(commit, 0, 8)

  defp time(nil), do: nil
  defp time(at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M:%S UTC")

  defp state_text("up_to_date"), do: "up to date"
  defp state_text("access_refused"), do: "access refused"
  defp state_text(state), do: state

  defp state_class("up_to_date"), do: "ok"
  defp state_class("paused"), do: "muted"
  defp state_class(state) when state in ["failed", "access_refused"], do: "error"
  defp state_class(_state), do: "warn"

  defp vulnerability_class(%{status: "vulnerable"}), do: "error"
  defp vulnerability_class(%{status: "clean", coverage: "full"}), do: "ok"
  defp vulnerability_class(_summary), do: "warn"

  defp use_text("ok"), do: "worked"
  defp use_text("refused"), do: "refused"

  defp use_class("ok"), do: "ok"
  defp use_class("refused"), do: "error"
end
