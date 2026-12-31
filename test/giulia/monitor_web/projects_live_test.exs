Code.require_file("../../support/github_stand_in.exs", __DIR__)

defmodule Giulia.MonitorWeb.ProjectsLiveTest do
  @moduledoc """
  The projects page shows the worker's project sources and changes them by
  the worker's rules. Where the worker manages no projects it offers nothing.
  """
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Giulia.Context.Indexer
  alias Giulia.Projects.Sources
  alias Giulia.Test.GitHubStandIn

  @endpoint Giulia.MonitorWeb.Endpoint
  @moduletag capture_log: true
  @files %{"GIULIA.md" => "# fixture\n", "lib/a.ex" => "defmodule PageSrc.A do\nend\n"}

  setup do
    hub = GitHubStandIn.new()
    start_supervised!({@endpoint, @endpoint.start_options(server: false)})

    on_exit(fn ->
      for name <- File.ls!(hub.root), path = Path.join(hub.root, name) do
        GitHubStandIn.wait_until(fn -> Indexer.forget(path) == :ok end)
        Giulia.Persistence.Store.close(path)
      end

      GitHubStandIn.delete(hub)
    end)

    %{hub: hub, conn: build_conn()}
  end

  defp managed(%{hub: hub}) do
    GitHubStandIn.enable()
    start_supervised!({Sources, GitHubStandIn.options(hub)})
    :ok
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, "/ui/projects")
    # A notice of the worker restarts the page's read, so one is not enough.
    GitHubStandIn.wait_until(fn -> not (render(view) =~ "Reading") end)
    view
  end

  defp add(view, name, fields \\ %{}) do
    fields = Map.merge(%{"name" => name, "url" => "https://github.com/acme/#{name}"}, fields)
    view |> element("#add-form") |> render_submit(fields)
    render_async(view, 5_000)
  end

  # The page learns of a change through the worker's notice alone: its own
  # timer is slower than this wait.
  defp eventually(view, text),
    do: GitHubStandIn.wait_until(fn -> render(view) =~ text end, 100)

  # Protects a workstation: the page neither offers nor performs any change.
  test "when the worker does not manage projects, the page says so and offers nothing",
       %{conn: conn, hub: hub} do
    view = open(conn)
    html = render(view)
    assert html =~ "Projects from GitHub are off"
    refute has_element?(view, "#add-form")
    refute has_element?(view, "#panel-projects")

    # A form sent anyway, by an old page or by hand, is refused by the worker.
    render_hook(view, "add", %{"name" => "app", "url" => "https://github.com/acme/app"})
    assert render_async(view, 5_000) =~ "are off on this node"
    render_hook(view, "remove", %{"delete_files" => "true"})
    assert File.ls!(hub.root) == []
  end

  # Protects: the lines are there also where projects are not managed, and one
  # that could not be checked does not look free of vulnerabilities.
  test "each project the worker knows has a line on its vulnerabilities", %{conn: conn, hub: hub} do
    path = Path.join(hub.root, "known")
    File.mkdir_p!(Path.join(path, "lib"))
    for {file, text} <- @files, do: File.write!(Path.join(path, file), text)
    {:ok, view, _html} = live(conn, "/ui/projects")

    # The page reads again when a graph is ready.
    Indexer.scan(path)
    in_table? = fn -> has_element?(view, "#panel-vulnerabilities tr", path) end
    GitHubStandIn.wait_until(in_table?)
    row = view |> element("#panel-vulnerabilities tr", path) |> render()
    assert row =~ ~s(class="warn")
    assert row =~ "unknown; the project has no mix.lock"
  end

  test "the menu leads to the page", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/ui/storage")
    assert html =~ ~s(href="/ui/projects")
  end

  describe "when the worker manages projects" do
    setup :managed

    test "the warnings are beside the form", %{conn: conn} do
      view = open(conn)
      form = view |> element("#panel-add") |> render()
      assert form =~ "Adding a repository runs its code"
      assert form =~ "Giulia has no login"
      assert render(view) =~ "No project yet."
    end

    test "a project is added, followed to its commit, and updated", %{conn: conn, hub: hub} do
      first = GitHubStandIn.commit(hub, "app", @files)
      view = open(conn)
      assert add(view, "app") =~ "app added"
      eventually(view, String.slice(first, 0, 8))
      eventually(view, "up to date")
      assert view |> element("#source-app") |> render() =~ "main (default)"
      refute view |> element("#add-form") |> render() =~ "acme/app"

      second = GitHubStandIn.commit(hub, "app", %{"lib/b.ex" => "defmodule PageSrc.B do\nend\n"})
      view |> element("#source-app button", "Update now") |> render_click()
      eventually(view, String.slice(second, 0, 8))
    end

    # Protects: the rules are the worker's, and a refusal keeps what was typed.
    test "a refused address is explained and stays in the form", %{conn: conn, hub: hub} do
      view = open(conn)
      html = add(view, "app", %{"url" => "https://example.org/acme/app"})
      assert html =~ "url must be https://github.com/"
      assert view |> element("#add-form") |> render() =~ "https://example.org/acme/app"

      assert add(view, "") =~ "the name must start with"
      File.mkdir_p!(Path.join(hub.root, "mine"))
      assert add(view, "mine") =~ "already exists"
      assert {:ok, []} = Sources.list()
    end

    # Protects: PUT replaces an entry, so adding a listed name again from the
    # form could silently change its branch.
    test "adding a listed name changes nothing", %{conn: conn, hub: hub} do
      GitHubStandIn.commit(hub, "app", @files)
      view = open(conn)
      add(view, "app")
      eventually(view, "up to date")
      assert add(view, "app", %{"branch" => "other"}) =~ "already listed"
      assert GitHubStandIn.source("app").branch == nil
    end

    test "a failure is shown with its reason", %{conn: conn} do
      view = open(conn)
      add(view, "missing")
      eventually(view, "failed")
      assert view |> element("#source-missing .error:last-child") |> render() =~ ~r/>\s*\S+/
    end

    test "a repository that cannot be analysed says why", %{conn: conn, hub: hub} do
      GitHubStandIn.commit(hub, "notes", %{"README.md" => "x"})
      view = open(conn)
      add(view, "notes")
      eventually(view, "cannot be analysed")
      assert render(view) =~ "mix.exs"
    end

    # Protects: files go only when asked for explicitly.
    test "removal asks first and keeps the files by default", %{conn: conn, hub: hub} do
      GitHubStandIn.commit(hub, "app", @files)
      path = Path.join(hub.root, "app")
      view = open(conn)
      add(view, "app")
      eventually(view, "up to date")

      view |> element("#source-app button", "Remove") |> render_click()
      assert {:ok, [_]} = Sources.list()
      view |> element("#remove-form button", "Cancel") |> render_click()
      refute has_element?(view, "#remove-form")

      view |> element("#source-app button", "Remove") |> render_click()
      view |> element("#remove-form") |> render_submit(%{})
      assert render_async(view, 5_000) =~ "app removed"
      eventually(view, "No project yet.")
      assert File.dir?(path)
    end

    test "a project is paused and resumed", %{conn: conn, hub: hub} do
      GitHubStandIn.commit(hub, "app", @files)
      path = Path.join(hub.root, "app")
      view = open(conn)
      add(view, "app")
      eventually(view, "up to date")
      GitHubStandIn.wait_until(fn -> path in Giulia.Knowledge.Store.list_projects() end)

      pause = element(view, "#source-app button", "Pause")
      assert render(pause) =~ "data-confirm"
      render_click(pause)
      eventually(view, "app paused")
      GitHubStandIn.wait_until(fn -> has_element?(view, "#source-app button", "Resume") end)
      refute has_element?(view, "#source-app button", "Update now")
      refute File.exists?(path)

      view |> element("#source-app button", "Resume") |> render_click()
      eventually(view, "up to date")
      assert File.dir?(path)
    end

    test "removal with the files deletes the clone", %{conn: conn, hub: hub} do
      GitHubStandIn.commit(hub, "app", @files)
      path = Path.join(hub.root, "app")
      view = open(conn)
      add(view, "app")
      eventually(view, "up to date")
      GitHubStandIn.wait_until(fn -> path in Giulia.Knowledge.Store.list_projects() end)

      view |> element("#source-app button", "Remove") |> render_click()
      view |> element("#remove-form") |> render_submit(%{"delete_files" => "true"})
      eventually(view, "No project yet.")
      refute File.exists?(path)
    end

    defp choose(view, name, text) do
      view
      |> file_input("#load-form", :list, [%{name: name, content: text, type: "application/json"}])
      |> render_upload(name)

      render_async(view, 5_000)
    end

    # Protects: choosing a file adds nothing until that is confirmed, and the
    # page names the token to store.
    test "a file is previewed, then loaded, and the page saves the same list",
         %{conn: conn, hub: hub} do
      GitHubStandIn.commit(hub, "app", @files)

      list = [
        %{name: "app", url: "https://github.com/acme/app.git", branch: nil, credential: nil},
        %{name: "bad", url: "https://example.org/x", branch: nil, credential: nil},
        %{name: "own", url: "https://github.com/acme/own.git", branch: "a b&é", credential: nil},
        %{name: "own", url: "https://github.com/acme/own.git", branch: "x/y", credential: "team"}
      ]

      view = open(conn)
      refute has_element?(view, "#save-projects")
      choose(view, "projects.json", Jason.encode!(%{sources: list}))
      report = view |> element("#load-report") |> render()
      assert report =~ ~r/Will be added:\s*app, own/
      assert report =~ "bad: url must be"
      assert report =~ ~r/Tokens to store, by these names:\s*team/
      assert {:ok, []} = Sources.list()

      view |> element("#load-report button", "Load") |> render_click()
      assert render_async(view, 5_000) =~ ~r/Added:\s*app, own/
      refute has_element?(view, ~s(button[phx-click="load"]))
      eventually(view, "The token team is not stored; needed by own")
      eventually(view, "team (not stored)")

      [_, data] =
        Regex.run(
          ~r/href="data:application\/json;charset=utf-8,([^"]*)"/,
          view |> element("#save-projects") |> render()
        )

      saved = data |> URI.decode() |> Jason.decode!()
      assert Enum.map(saved["sources"], & &1["name"]) == ["app", "own"]
      assert List.last(saved["sources"])["branch"] == "x/y"
    end

    test "a file that is no saved list is refused, and a preview can be cancelled",
         %{conn: conn} do
      view = open(conn)
      assert choose(view, "a.json", "[{") =~ "a.json: not a JSON file"
      assert choose(view, "b.json", "[]") =~ "a saved list is a JSON object"
      choose(view, "c.json", ~s({"sources": []}))
      refute has_element?(view, ~s(button[phx-click="load"]))
      view |> element("#load-report button", "Cancel") |> render_click()
      refute has_element?(view, "#load-report")
    end

    test "a list the worker cannot read is reported", %{conn: conn, hub: hub} do
      stop_supervised!(Sources)
      File.mkdir_p!(Path.dirname(hub.file))
      File.write!(hub.file, "[{")
      start_supervised!({Sources, GitHubStandIn.options(hub)})
      view = open(conn)
      assert render(view) =~ "project_sources.json"
      refute has_element?(view, "#add-form")
    end
  end
end
