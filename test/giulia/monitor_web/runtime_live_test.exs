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

  test "with no finished observation the panel says so", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/ui/runtime")
    assert render_async(view, 10_000) =~ "None yet: a stopped observation is summarised here."
  end

  describe "connection panel" do
    defp connection_panel(runtime, open \\ nil) do
      runtime =
        Map.merge(
          %{
            monitor: %{phase: :watch, profiles_count: 0},
            observation: %{status: "idle"},
            samples: [],
            observations: []
          },
          runtime
        )

      render_component(&RuntimeComponents.connection_panel/1, %{
        runtime: runtime,
        observation: open
      })
    end

    defp sample(memory, rate, processes) do
      %{
        timestamp: "2026-12-17T08:00:00Z",
        metrics: %{
          memory_mb: memory,
          process_count: 80,
          run_queue: 1,
          schedulers_online: 4,
          reductions_per_sec: rate,
          ets_tables: 24
        },
        hot_processes: processes
      }
    end

    @observing %{
      status: "observing",
      node: "demo@demo.local",
      started_at: "2026-12-17T08:00:00Z",
      snapshots_pushed: 2,
      elapsed_seconds: 10
    }

    test "a running observation shows its latest sample, trend and hottest processes" do
      consumer = %{
        pid: "#PID<0.1.0>",
        module: nil,
        reductions: 900,
        memory_kb: 12.0,
        message_queue: 4200
      }

      html =
        connection_panel(%{
          observation: @observing,
          samples: [sample(40.0, 0, []), sample(55.5, 2_500_000, [consumer])]
        })

      assert html =~ "<h3>demo@demo.local</h3>"
      assert html =~ "55.5 MB"
      assert html =~ "2500000"
      assert html =~ "Trend (last 2 samples)"
      assert html =~ "#PID&lt;0.1.0&gt;"
      assert html =~ ~r/class="warn">4200/
      assert html =~ "Stop observing"
    end

    test "a running observation without a sample yet shows no node block" do
      html = connection_panel(%{observation: @observing, samples: []})
      refute html =~ "<h3>demo@demo.local</h3>"
    end

    @finished %{
      session_id: "obs_1",
      node: "demo@demo.local",
      started_at: "2026-12-17T08:00:00Z",
      duration_ms: 42_000,
      snapshots_processed: 9,
      profile: %{
        peak: %{memory_mb: 61.0, memory_delta_mb: 20.0, process_count: 90, run_queue: 3},
        hot_modules: [
          %{module: ":proc_lib", reductions_pct: 80.0, memory_mb: 1.0, sample_count: 9}
        ],
        bottleneck_analysis: [":proc_lib consumed 80.0% of CPU."]
      }
    }

    test "a finished observation is one line until opened, then shows its profile" do
      closed = connection_panel(%{observations: [@finished]})
      assert closed =~ "demo@demo.local · 2026-12-17T08:00:00Z · 42 s · 9 samples"
      refute closed =~ "Peak:"

      open = connection_panel(%{observations: [@finished]}, "obs_1")
      assert open =~ "Peak: 61.0 MB (+20.0 MB)"
      assert open =~ ":proc_lib consumed 80.0% of CPU."
    end

    test "a finished observation without a duration or profile still lists" do
      bare = Map.drop(@finished, [:duration_ms, :profile])
      html = connection_panel(%{observations: [bare]}, "obs_1")
      assert html =~ "demo@demo.local · 2026-12-17T08:00:00Z · – · 9 samples"
      refute html =~ "Peak:"
    end

    test "a worker that cannot be read is reported" do
      html = connection_panel(%{observations: {:error, {:worker_unreachable, :noconnection}}})
      assert html =~ "Unavailable: {:worker_unreachable, :noconnection}"
      refute html =~ "None yet"
    end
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
