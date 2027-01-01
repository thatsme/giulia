defmodule Giulia.MonitorWeb.MonitorLiveTest do
  @moduledoc """
  The monitor interface end to end on this node (standing in for the
  worker): the endpoint still serves the daemon API; the page opens a
  project on its focus module, expands and selects modules, follows
  graph-ready notices and recorded events, and shows failures instead
  of crashing.
  """
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Giulia.Context.Indexer
  alias Giulia.Monitor.{Notices, Panels}

  @endpoint Giulia.MonitorWeb.Endpoint

  # Hub -> Leaf, Hub -> Other; Other -> Far (two edges from Hub). Leaf
  # implements GenServer, a module outside the project.
  @files %{
    "lib/hub.ex" =>
      "defmodule LiveFx.Hub do\n  def run, do: {LiveFx.Leaf.run(), LiveFx.Other.run()}\nend\n",
    "lib/leaf.ex" =>
      "defmodule LiveFx.Leaf do\n  use GenServer\n  def init(arg), do: {:ok, arg}\n  def run, do: :ok\nend\n",
    "lib/other.ex" => "defmodule LiveFx.Other do\n  def run, do: LiveFx.Far.run()\nend\n",
    "lib/far.ex" => "defmodule LiveFx.Far do\n  def run, do: :ok\nend\n"
  }

  setup_all do
    project = Path.join(System.tmp_dir!(), "giulia_live_#{System.unique_integer([:positive])}")

    for {rel, source} <- @files do
      file = Path.join(project, rel)
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, source)
    end

    File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")
    # The graph answers before its metrics are cached. A page opened between
    # the two reads everything again when the notice arrives, in the middle
    # of a test, so the setup waits for the notice.
    :ok = Notices.subscribe_graph(node())
    :ok = Indexer.scan(project)
    assert_receive {:graph_ready, ^project}, 30_000
    wait_until(fn -> match?({:ok, _}, Panels.neighbourhood(project, "LiveFx.Hub")) end)

    on_exit(fn -> File.rm_rf!(project) end)
    %{project: project}
  end

  setup do
    start_supervised!({@endpoint, @endpoint.start_options(server: false)})
    %{conn: build_conn()}
  end

  test "paths outside /ui reach the daemon API", %{conn: conn} do
    conn = get(conn, "/health")

    assert conn.status == 200
    assert %{"status" => "ok"} = Jason.decode!(conn.resp_body)
  end

  # Protects: the first (HTTP) render reads ?project= from the query string;
  # live/2 passes params itself and would not notice it unread.
  test "a plain GET renders the project named in the query", ctx do
    html = ctx.conn |> get(ui(ctx.project, "LiveFx.Hub")) |> html_response(200)

    assert html =~ "Project status"
    refute html =~ "Choose a project."
  end

  # Protects the upgrade path: the asset addresses change with the build, so
  # a browser does not keep the previous build's script and style sheet.
  test "assets are linked with the build number and served at that address", ctx do
    v = Giulia.Version.build()
    html = ctx.conn |> get("/ui") |> html_response(200)

    assert html =~ "/ui/assets/app.css?v=#{v}"
    assert html =~ "/ui/assets/app.js?v=#{v}"
    assert build_conn() |> get("/ui/assets/app.css?v=#{v}") |> response(200) =~ ".canvas"
  end

  test "without a project the page asks for one", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/ui")
    assert html =~ "Choose a project."
  end

  test "a project opens on its focus with the neighbours at depth 1", ctx do
    {:ok, view, html} = live(ctx.conn, ui(ctx.project, "LiveFx.Hub"))

    assert html =~ "Project status"
    assert_push_event(view, "graph:patch", %{nodes: nodes, edges: edges, remove: []}, 5_000)
    assert node_ids(nodes) == ["LiveFx.Hub", "LiveFx.Leaf", "LiveFx.Other"]
    assert Enum.find(nodes, &(&1.id == "LiveFx.Hub")).focus
    assert length(edges) == 2
  end

  test "a project without a focus opens on one of its modules", ctx do
    {:ok, view, _html} = live(ctx.conn, ui(ctx.project, nil))

    assert_push_event(view, "graph:patch", %{nodes: [_ | _]}, 5_000)
  end

  test "expanding a module sends only what the browser lacks", ctx do
    {:ok, view, _html} = live(ctx.conn, ui(ctx.project, "LiveFx.Hub"))
    assert_push_event(view, "graph:patch", %{nodes: [_ | _]}, 5_000)

    render_hook(view, "expand", %{"id" => "LiveFx.Other"})

    assert_push_event(view, "graph:patch", %{nodes: nodes, remove: []}, 5_000)
    assert node_ids(nodes) == ["LiveFx.Far"]
  end

  test "selecting a module shows its details", ctx do
    {:ok, view, _html} = live(ctx.conn, ui(ctx.project, "LiveFx.Hub"))

    html = render_hook(view, "select", %{"id" => "LiveFx.Leaf"})
    assert html =~ "LiveFx.Leaf"
    assert html =~ "Heatmap"
  end

  # Protects: choosing a module from an analysis list (or the focus field)
  # shows it in the Module panel, not only in the graph.
  test "a new focus is also shown in the Module panel", ctx do
    {:ok, view, _html} = live(ctx.conn, ui(ctx.project, "LiveFx.Hub"))
    render_async(view, 10_000)

    render_click(view, "focus", %{"module" => "LiveFx.Far"})
    html = render(view)

    assert html =~ ~r/<h3>\s*LiveFx.Far\s*<\/h3>/
    assert html =~ "Heatmap"
  end

  test "a module that left the graph is reported, not a crash", ctx do
    {:ok, view, _html} = live(ctx.conn, ui(ctx.project, "LiveFx.Hub"))

    assert render_hook(view, "select", %{"id" => "LiveFx.Gone"}) =~
             "LiveFx.Gone is not in the graph."

    assert render_hook(view, "expand", %{"id" => "LiveFx.Gone"}) =~ "is not in the graph"
  end

  test "an unknown focus is reported and the canvas stays empty", ctx do
    {:ok, view, _html} = live(ctx.conn, ui(ctx.project, "LiveFx.Nope"))

    assert render_async(view, 10_000) =~ "LiveFx.Nope is not in the graph."
    refute_push_event(view, "graph:patch", %{}, 200)
  end

  test "a project never indexed is reported as not ready", %{conn: conn} do
    path = "/projects/never_indexed_live_#{System.unique_integer([:positive])}"
    {:ok, view, _html} = live(conn, ui(path, nil))
    html = render_async(view, 10_000)

    assert html =~ ~r/Not indexed|Scan in progress/
    assert html =~ "class=\"canvas-message warn\""
  end

  test "depth 0 shows the focus alone; an out-of-range depth is ignored", ctx do
    {:ok, view, _html} = live(ctx.conn, ui(ctx.project, "LiveFx.Hub"))
    assert_push_event(view, "graph:patch", %{nodes: [_ | _]}, 5_000)

    render_change(view, "graph_options", %{
      "depth" => "0",
      "exclude" => "test/",
      "group_depth" => ""
    })

    assert_push_event(view, "graph:patch", %{nodes: [], remove: removed}, 5_000)
    assert "LiveFx.Leaf" in removed and "LiveFx.Other" in removed
    refute "LiveFx.Hub" in removed

    render_change(view, "graph_options", %{
      "depth" => "-1",
      "exclude" => "test/",
      "group_depth" => ""
    })

    refute_push_event(view, "graph:patch", %{}, 200)
  end

  test "modules outside the project appear only when asked for", ctx do
    {:ok, view, _html} = live(ctx.conn, ui(ctx.project, "LiveFx.Hub"))
    assert_push_event(view, "graph:patch", %{nodes: [_ | _]}, 5_000)

    options = %{"depth" => "2", "exclude" => "test/", "group_depth" => ""}
    render_change(view, "graph_options", options)
    assert_push_event(view, "graph:patch", %{nodes: nodes}, 5_000)
    refute "GenServer" in node_ids(nodes)

    render_change(view, "graph_options", Map.put(options, "external", "true"))
    assert_push_event(view, "graph:patch", %{nodes: nodes}, 5_000)
    assert node_ids(nodes) == ["GenServer"]

    render_change(view, "graph_options", Map.put(options, "external", "false"))
    assert_push_event(view, "graph:patch", %{remove: removed}, 5_000)
    assert "GenServer" in removed
  end

  # Protects: the filters act on the loaded modules without a new read, and
  # the page says how many it leaves out.
  test "edge kinds, minimum fan and the node cap filter the drawn graph", ctx do
    {:ok, view, _html} = live(ctx.conn, ui(ctx.project, "LiveFx.Hub"))
    assert_push_event(view, "graph:patch", %{edges: [_ | _]}, 5_000)

    options = %{"depth" => "1", "exclude" => "test/", "group_depth" => ""}

    render_change(view, "graph_options", Map.put(options, "kinds", [""]))
    assert_push_event(view, "graph:patch", %{edges: [], remove: removed}, 5_000)
    assert Enum.any?(removed, &String.contains?(&1, "|"))

    render_change(view, "graph_options", Map.put(options, "max_nodes", "1"))
    assert_push_event(view, "graph:patch", %{remove: removed}, 5_000)
    assert "LiveFx.Leaf" in removed and "LiveFx.Other" in removed
    assert render(view) =~ "2 loaded modules not shown"

    render_change(
      view,
      "graph_options",
      Map.merge(options, %{"max_nodes" => "", "min_fan_in" => "99"})
    )

    assert render(view) =~ "2 loaded modules not shown"

    render_change(
      view,
      "graph_options",
      Map.merge(options, %{"min_fan_in" => "0", "max_nodes" => "-3"})
    )

    assert_push_event(view, "graph:patch", %{nodes: nodes}, 5_000)
    assert "LiveFx.Leaf" in node_ids(nodes)
    refute render(view) =~ "not shown"
  end

  # Protects: a page opened before the project is ready (no focus could be
  # chosen) draws the graph once the scan completes, without a reload.
  test "a page opened before the scan shows the graph when it completes", %{conn: conn} do
    project =
      Path.join(System.tmp_dir!(), "giulia_live_late_#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(project, "lib"))
    File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")

    File.write!(
      Path.join(project, "lib/late.ex"),
      "defmodule LateFx.A do\n  def run, do: LateFx.B.run()\nend\n"
    )

    File.write!(
      Path.join(project, "lib/b.ex"),
      "defmodule LateFx.B do\n  def run, do: :ok\nend\n"
    )

    on_exit(fn -> File.rm_rf!(project) end)

    {:ok, view, _html} = live(conn, ui(project, nil))
    html = render_async(view, 10_000)
    assert html =~ "class=\"canvas-message warn\""
    refute html =~ "Scan completed"

    :ok = Indexer.scan(project)

    assert_push_event(view, "graph:patch", %{nodes: [_ | _] = nodes}, 30_000)
    assert node_ids(nodes) == ["LateFx.A", "LateFx.B"]

    html = render(view)
    assert html =~ "Scan completed"
    refute html =~ ~r/Not indexed|Scan in progress/
  end

  test "a graph-ready notice for the project reads the graph again", ctx do
    {:ok, view, _html} = live(ctx.conn, ui(ctx.project, "LiveFx.Hub"))
    assert_push_event(view, "graph:patch", %{nodes: [_ | _]}, 5_000)

    send(view.pid, {:graph_ready, "/projects/some_other_project"})
    refute_push_event(view, "graph:patch", %{}, 200)

    send(view.pid, {:graph_ready, ctx.project})
    assert render(view) =~ "Scan completed"
    refute_push_event(view, "graph:patch", %{}, 200)
  end

  test "an analysis lists its modules and highlights them", ctx do
    {:ok, view, _html} = live(ctx.conn, ui(ctx.project, "LiveFx.Hub"))

    render_change(view, "analysis", %{"kind" => "dead_code"})
    html = render_async(view, 30_000)

    assert html =~ "highlighted in the graph"
    assert_push_event(view, "graph:overlay", %{ids: ids}, 5_000)
    assert is_list(ids)

    assert render_change(view, "analysis", %{"kind" => "nope"}) =~ "Unknown analysis"
  end

  test "the header menu links both pages, keeping the project", ctx do
    {:ok, _view, html} = live(ctx.conn, ui(ctx.project, "LiveFx.Hub"))
    query = URI.encode_query(%{"project" => ctx.project})

    assert html =~ ~s(href="/ui/requests?#{query}")
    assert html =~ ~s(href="/ui?#{query}")
  end

  # Protects: the periodic status read runs in the background and its
  # result reaches the status panel.
  test "the periodic status read updates the status panel", ctx do
    {:ok, view, _html} = live(ctx.conn, ui(ctx.project, "LiveFx.Hub"))

    send(view.pid, :refresh_status)
    html = render_async(view, 30_000)

    assert html =~ "Project status"
    assert html =~ ~r/class="ok">\s*idle/
  end

  # Protects the feedback on opening a project: the page used to read
  # status, modules and graph before drawing anything, and showed nothing
  # for as long as a busy worker took.
  test "opening a project says the graph is loading, then draws it", ctx do
    {:ok, view, html} = live(ctx.conn, ui(ctx.project, "LiveFx.Hub"))

    assert html =~ "Loading the graph of #{ctx.project}"
    assert html =~ "Reading…"

    html = render_async(view, 10_000)
    refute html =~ "Loading the graph of"
    assert_push_event(view, "graph:patch", %{nodes: [_ | _]}, 5_000)
  end

  test "switching project clears the graph at once and loads the new one", ctx do
    other = "/projects/never_indexed_switch_#{System.unique_integer([:positive])}"
    {:ok, view, _html} = live(ctx.conn, ui(ctx.project, "LiveFx.Hub"))
    render_async(view, 10_000)
    assert_push_event(view, "graph:patch", %{nodes: [_ | _]}, 5_000)

    html = render_change(view, "project", %{"project" => other})

    assert html =~ "Loading the graph of #{other}"
    assert_push_event(view, "graph:patch", %{remove: [_ | _]}, 5_000)
    assert render_async(view, 10_000) =~ ~r/Not indexed|Scan in progress/
  end

  # Protects the selection made while a project is still loading: the
  # late result of the first project must not replace the second.
  test "a project chosen while another is loading is the one shown", ctx do
    other = "/projects/never_indexed_race_#{System.unique_integer([:positive])}"
    {:ok, view, _html} = live(ctx.conn, ui(ctx.project, "LiveFx.Hub"))

    render_change(view, "project", %{"project" => other})
    html = render_async(view, 10_000)

    assert html =~ ~r/Not indexed|Scan in progress/
    refute html =~ "Loading the graph of"
    refute html =~ "LiveFx.Hub"
  end

  test "a project scanned while the page is open joins the project list", %{conn: conn} do
    project =
      Path.join(System.tmp_dir!(), "giulia_live_new_#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(project, "lib"))
    File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")
    File.write!(Path.join(project, "lib/a.ex"), "defmodule NewFx.A do\nend\n")
    on_exit(fn -> File.rm_rf!(project) end)

    {:ok, view, html} = live(conn, "/ui")
    refute html =~ project

    :ok = Indexer.scan(project)
    wait_until(fn -> render(view) =~ project end)
  end

  defp ui(project, nil), do: "/ui?" <> URI.encode_query(%{"project" => project})

  defp ui(project, focus),
    do: "/ui?" <> URI.encode_query(%{"project" => project, "focus" => focus})

  defp node_ids(nodes), do: nodes |> Enum.map(& &1.id) |> Enum.sort()

  defp wait_until(fun, attempts \\ 600) do
    cond do
      fun.() -> :ok
      attempts > 0 -> Process.sleep(50) && wait_until(fun, attempts - 1)
      true -> flunk("condition never met")
    end
  end
end
