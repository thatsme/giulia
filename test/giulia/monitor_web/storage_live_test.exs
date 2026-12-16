defmodule Giulia.MonitorWeb.StorageLiveTest do
  @moduledoc """
  The storage page: nothing runs until asked; each action shows its
  verdict and report when it answers, and a project not ready is a
  passing state, not a crash.
  """
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Giulia.Context.Indexer
  alias Giulia.Monitor.Panels

  @endpoint Giulia.MonitorWeb.Endpoint

  setup_all do
    project =
      Path.join(System.tmp_dir!(), "giulia_storage_live_#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(project, "lib"))
    File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")

    File.write!(
      Path.join(project, "lib/a.ex"),
      "defmodule StoreLiveFx.A do\n  def run, do: :ok\nend\n"
    )

    :ok = Indexer.scan(project)
    wait_until(fn -> match?({:ok, _}, Panels.neighbourhood(project, "StoreLiveFx.A")) end)

    on_exit(fn -> File.rm_rf!(project) end)
    %{project: project}
  end

  setup do
    start_supervised!({@endpoint, @endpoint.start_options(server: false)})
    %{conn: build_conn()}
  end

  test "without a project the page asks for one", %{conn: conn} do
    {:ok, _view, html} = live(conn, "/ui/storage")
    assert html =~ "Choose a project."
  end

  test "nothing runs until asked; a check shows its verdict and report", ctx do
    {:ok, view, html} = live(ctx.conn, page(ctx.project))
    refute html =~ "Result:"

    render_click(view, "check", %{"check" => "cache"})
    html = render_async(view, 30_000)

    assert html =~ ~r/Result: (ok|no_cache)/
    assert html =~ "Report"
  end

  test "compaction answers; an unknown check does nothing", ctx do
    {:ok, view, _html} = live(ctx.conn, page(ctx.project))

    render_submit(view, "compact", %{})
    assert render_async(view, 30_000) =~ "Result: compacting"

    render_click(view, "check", %{"check" => "drop_all"})
    refute render(view) =~ "Running…"
  end

  test "a project never indexed is reported, not raised", %{conn: conn} do
    path = "/projects/never_indexed_storage_live_#{System.unique_integer([:positive])}"
    {:ok, view, _html} = live(conn, page(path))

    render_click(view, "check", %{"check" => "l2"})
    assert render_async(view, 30_000) =~ ~r/class="warn">\s*(Not indexed|Scan in progress)/
  end

  defp page(project), do: "/ui/storage?" <> URI.encode_query(%{"project" => project})

  defp wait_until(fun, attempts \\ 600) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition not met")
      true -> Process.sleep(50) && wait_until(fun, attempts - 1)
    end
  end
end
