defmodule Giulia.MonitorWeb.RequestsLiveTest do
  @moduledoc """
  The request feed page: recorded events of the worker (this node here),
  newest first, filtered by project and path prefixes; anything the event
  store holds that is not an event is skipped, not a crash.
  """
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  @endpoint Giulia.MonitorWeb.Endpoint
  @project "/projects/requests_fixture"

  setup do
    start_supervised!({@endpoint, @endpoint.start_options(server: false)})
    %{conn: build_conn()}
  end

  test "events appear, filtered by project and path", %{conn: conn} do
    {:ok, view, _html} = live(conn, page(@project))

    send(view.pid, {:monitor_event, http_event("/api/knowledge/cycles", @project)})
    send(view.pid, {:monitor_event, http_event("/api/knowledge/stats", "/projects/elsewhere")})
    html = render(view)

    assert html =~ "/api/knowledge/cycles"
    refute html =~ "/api/knowledge/stats"

    render_change(view, "events_filter", %{
      "only_project" => "true",
      "hidden" => "/api/knowledge/heat"
    })

    send(view.pid, {:monitor_event, http_event("/api/knowledge/heatmap", @project)})
    refute render(view) =~ "/api/knowledge/heatmap"
  end

  test "without the project filter every project's events appear", %{conn: conn} do
    {:ok, view, _html} = live(conn, page(@project))

    render_change(view, "events_filter", %{"only_project" => "false", "hidden" => ""})
    send(view.pid, {:monitor_event, http_event("/api/knowledge/coupling", "/projects/elsewhere")})

    assert render(view) =~ "/api/knowledge/coupling"
  end

  test "an empty hidden list hides nothing; blanks between commas are ignored", %{conn: conn} do
    {:ok, view, _html} = live(conn, page(@project))

    render_change(view, "events_filter", %{"only_project" => "true", "hidden" => " , ,"})
    send(view.pid, {:monitor_event, http_event("/api/knowledge/audit", @project)})

    assert render(view) =~ "/api/knowledge/audit"
  end

  test "terms that are not events are skipped", %{conn: conn} do
    {:ok, view, _html} = live(conn, page(@project))

    send(view.pid, {:monitor_event, 42})
    send(view.pid, {:monitor_event, nil})
    send(view.pid, {:monitor_event, http_event("/api/knowledge/after", @project)})

    assert render(view) =~ "/api/knowledge/after"
  end

  test "the menu marks this page and links the graph page with the project", %{conn: conn} do
    {:ok, _view, html} = live(conn, page(@project))

    assert html =~ ~s(href="/ui?#{URI.encode_query(%{"project" => @project})}")
    assert html =~ ~r/class="current"[^>]*>\s*Requests/
  end

  test "without a project every project's events appear", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/ui/requests")

    send(view.pid, {:monitor_event, http_event("/api/knowledge/any", "/projects/whatever")})
    assert render(view) =~ "/api/knowledge/any"
  end

  defp page(project), do: "/ui/requests?" <> URI.encode_query(%{"project" => project})

  defp http_event(path, project) do
    %{
      event: "giulia.http.stop",
      measurements: %{duration_ms: 3},
      metadata: %{method: "GET", path: path, status: 200, project: project, resp_body: "{}"},
      timestamp: DateTime.utc_now()
    }
  end
end
