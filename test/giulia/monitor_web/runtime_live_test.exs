defmodule Giulia.MonitorWeb.RuntimeLiveTest do
  @moduledoc """
  The runtime page on this node (standing in for both the monitor and the
  worker): it shows the pulse, trends and top processes once read, refuses
  an observation form without a node or with a bad interval, reports a
  node it cannot reach as an error, and ignores an unknown metric.
  """
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias Giulia.MonitorWeb.RuntimeComponents

  @endpoint Giulia.MonitorWeb.Endpoint

  setup do
    start_supervised!({@endpoint, @endpoint.start_options(server: false)})
    %{conn: build_conn()}
  end

  test "the first render reads nothing; the connected page shows the runtime", %{conn: conn} do
    html = conn |> get("/ui/runtime") |> html_response(200)
    assert html =~ "Reading…"

    {:ok, view, _html} = live(conn, "/ui/runtime")
    html = render_async(view, 10_000)

    assert html =~ "Processes"
    assert html =~ "Top processes"
    assert html =~ "Trend (last 20 samples)"
    # This node runs no burst monitor.
    assert html =~ "burst profiling runs on the monitor node only"
  end

  test "the top processes follow the chosen metric; an unknown one is ignored", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/ui/runtime")
    render_async(view, 10_000)

    render_change(view, "metric", %{"metric" => "memory"})
    assert render_async(view, 10_000) =~ ~r/<option value="memory" selected/

    render_change(view, "metric", %{"metric" => "atoms"})
    assert render(view) =~ ~r/<option value="memory" selected/
  end

  test "an observation needs a node and an interval of at least 100 ms", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/ui/runtime")
    render_async(view, 10_000)

    html = render_submit(view, "observe_start", %{"node" => " ", "interval_ms" => "5000"})
    assert html =~ "A node name is required."

    for bad <- ["0", "-1", "99", "", "abc"] do
      html = render_submit(view, "observe_start", %{"node" => "a@b", "interval_ms" => bad})
      assert html =~ "at least 100"
    end
  end

  # Protects: a failed connection is shown, not raised, and starts nothing.
  test "a node that cannot be reached is reported", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/ui/runtime")
    render_async(view, 10_000)

    render_submit(view, "observe_start", %{
      "node" => "nobody@unreachable.invalid",
      "cookie" => "",
      "interval_ms" => "1000"
    })

    html = render_async(view, 30_000)
    assert html =~ ~r/class="error">\s*connection_failed/
    refute html =~ "Stop observing"
  end

  test "stopping without an observation says so", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/ui/runtime")
    render_async(view, 10_000)

    render_click(view, "observe_stop", %{})
    assert render_async(view, 10_000) =~ "not_observing: No observation is active"
  end

  describe "profiles panel" do
    defp profiles_panel(profiles, open) do
      runtime = %{profiles: profiles, monitor: %{phase: :watch}}

      render_component(&RuntimeComponents.profiles_panel/1, %{runtime: runtime, profile: open})
    end

    @profile %{
      id: "2026-12-16T10:00:00Z",
      timestamp: "2026-12-16T10:00:00Z",
      duration_ms: 4200,
      snapshot_count: 3,
      peak: %{memory_mb: 300.0, memory_delta_mb: 40.0, process_count: 700, run_queue: 2},
      hot_modules: [%{module: "App.Hot", reductions_pct: 62.5, memory_mb: 3.1, sample_count: 3}],
      bottleneck_analysis: ["App.Hot consumed 62.5% of CPU."]
    }

    test "a monitor without bursts says so" do
      html = profiles_panel([], nil)
      assert html =~ "No burst recorded."
      refute html =~ "monitor node only"
    end

    test "a closed profile is one line; an open one shows its peak and hot modules" do
      closed = profiles_panel([@profile], nil)
      assert closed =~ "4200 ms · 3 samples"
      refute closed =~ "App.Hot"

      open = profiles_panel([@profile], @profile.id)
      assert open =~ "Peak: 300.0 MB (+40.0 MB)"
      assert open =~ "App.Hot consumed 62.5% of CPU."
      assert open =~ "62.5"
    end
  end
end
