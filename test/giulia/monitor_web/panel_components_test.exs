defmodule Giulia.MonitorWeb.PanelComponentsTest do
  @moduledoc """
  The graph panel's message: a project not ready is a passing state
  (yellow), a project ready but still computing its metrics says so, and
  a failure is an error (red).
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Giulia.MonitorWeb.PanelComponents

  @base %{
    focus: nil,
    depth: 1,
    max_depth: 3,
    exclude: "test/",
    external: false,
    group_depth: nil,
    modules: [],
    ready_at: nil
  }

  defp graph_panel(assigns),
    do: render_component(&PanelComponents.graph_panel/1, Map.merge(@base, assigns))

  test "a scan in progress is a passing state" do
    html = graph_panel(%{error: {:not_ready, %{state: :scan_in_progress, reason: "scanning"}}})

    assert html =~ ~r/class="canvas-message warn">\s*Scan in progress/
  end

  test "ready but preparing metrics says the scan completed" do
    html =
      graph_panel(%{
        error: {:not_ready, %{state: :scan_in_progress, reason: "scanning"}},
        preparing: true
      })

    assert html =~ "Scan completed — preparing the graph metrics"
    refute html =~ "Scan in progress"
  end

  test "a failure is an error; no message without one" do
    assert graph_panel(%{error: {:error, {:not_found, "X"}}}) =~
             ~r/class="canvas-message error">\s*X is not in the graph/

    refute graph_panel(%{error: nil}) =~ ~r/class="(warn|error)"/
  end

  test "a completed scan shows its time when there is no error" do
    html = graph_panel(%{error: nil, ready_at: ~U[2026-12-16 10:11:12Z]})
    assert html =~ "Scan completed at 10:11:12"
  end

  describe "status panel scans" do
    defp status_panel(scans) do
      status = %{status: %{status: :idle, file_count: 3}, stats: nil, scans: scans}
      render_component(&PanelComponents.status_panel/1, %{status: status})
    end

    test "no scans says so" do
      assert status_panel([]) =~ "none since the daemon started"
    end

    test "the newest scan is summarized; failures are errors with their reason" do
      scans = [
        %{
          kind: "refresh",
          started_at: ~U[2026-12-16 10:00:00Z],
          duration_ms: 2500,
          outcome: "failed",
          files: 0,
          error: "boom"
        },
        %{
          kind: "warm restore",
          started_at: ~U[2026-12-16 09:00:00Z],
          duration_ms: nil,
          outcome: "ok",
          files: 3,
          error: nil
        }
      ]

      html = status_panel(scans)

      assert html =~ "refresh at 10:00:00, failed, 0 files, 2.5 s"
      assert html =~ ~r/class="error" title="boom"/
      assert html =~ "warm restore"
    end
  end

  describe "supervision panel" do
    defp supervision_panel(supervision, modules \\ []),
      do:
        render_component(&PanelComponents.supervision_panel/1, %{
          supervision: supervision,
          modules: modules
        })

    test "nothing before a read; reading; failures as errors" do
      refute supervision_panel(nil) =~ "Reading"
      assert supervision_panel(:loading) =~ "Reading…"
      assert supervision_panel({:error, :missing_path}) =~ ~r/class="error">\s*No project chosen/
    end

    test "a project without supervisors says so" do
      tree = %{roots: [], edges: [], supervisor_count: 0, supervised_count: 0}
      assert supervision_panel({:ok, tree}) =~ "No supervisor found"
    end

    test "nested children with strategy and flags; project modules focus the graph" do
      tree = %{
        roots: [
          %{
            key: "App.Sup",
            children: [
              %{
                key: "App.Worker",
                children: [],
                restart: :temporary,
                order: 0,
                conditional: true
              },
              %{
                key: "App.Dyn",
                children: [],
                dynamic: true,
                children_unresolved: true,
                restart: :permanent,
                order: 1,
                conditional: false
              }
            ]
          }
        ],
        edges: [
          %{from: "App.Sup", to: "App.Worker", strategy: "one_for_all"},
          %{from: "App.Sup", to: "App.Dyn", strategy: "one_for_all"}
        ],
        supervisor_count: 2,
        supervised_count: 2
      }

      html = supervision_panel({:ok, tree}, ["App.Worker"])

      assert html =~ "2 supervisors · 2 supervised processes"
      assert html =~ "one_for_all"
      assert html =~ "temporary · conditional"
      assert html =~ "dynamic"
      assert html =~ "children not resolved"
      assert html =~ ~r/phx-value-module="App.Worker"/
      refute html =~ ~r/phx-value-module="App.Sup"/
      refute html =~ "permanent"
    end
  end

  describe "storage panel" do
    defp storage_panel(results),
      do: render_component(&PanelComponents.storage_panel/1, %{results: results})

    test "no action run shows no result" do
      refute storage_panel(%{}) =~ "Result:"
    end

    # Protects: reports give `overall` as an atom or a string; both read alike.
    test "a pass is ok and a fail an error, as atom or string" do
      assert storage_panel(%{l2: {:ok, %{overall: "pass"}}}) =~ ~r/class="ok">\s*Result: pass/
      assert storage_panel(%{l3: {:ok, %{overall: :fail}}}) =~ ~r/class="error">\s*Result: fail/

      assert storage_panel(%{cache: {:ok, %{status: "no_cache"}}}) =~
               ~r/class="warn">\s*Result: no_cache/
    end

    test "a running action disables its button; a failure is shown" do
      html = storage_panel(%{cache: :running, l2: {:error, {:storage_crashed, :boom}}})

      assert html =~ "Running…"
      assert html =~ ~r/phx-value-check="cache"\s+disabled/
      assert html =~ "The action failed: :boom"
    end
  end
end
