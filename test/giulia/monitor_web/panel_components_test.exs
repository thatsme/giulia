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

  describe "tool findings" do
    @details %{
      module: "M",
      details: "",
      heatmap: %{zone: "green", score: 1, breakdown: nil, file: "lib/m.ex"},
      change_risk: nil,
      hot_spots: []
    }

    defp details_panel(findings) do
      render_component(&PanelComponents.details_panel/1, %{
        details: {:ok, Map.put(@details, :findings, findings)},
        unresolved: nil
      })
    end

    test "findings are listed with their severity, tool and target" do
      html =
        details_panel(%{
          tools: [:coverage, :sobelow],
          list: [
            %{tool: :sobelow, severity: :error, check: "SQL.Query", function: "run", arity: 1, line: 4, message: "SQL injection"},
            %{tool: :coverage, severity: :warning, check: "uncovered", function: "go", arity: 0, line: 9, message: "not run by any test"},
            %{tool: :sobelow, severity: :info, check: "Config.HTTPS", line: nil, message: "HTTPS not enabled"}
          ]
        })

      assert html =~ "1 error · 1 warning · 1 info"
      assert html =~ ~r/class="error">\s*error/
      assert html =~ "run/1"
      assert html =~ "SQL injection"
      assert html =~ ~r/<td>\s*module\s*<\/td>/
    end

    test "no output ingested, nothing on the module, and an older details map" do
      assert details_panel(%{tools: [], list: []}) =~ "no tool output ingested for this project"
      assert details_panel(%{tools: [:credo], list: []}) =~ "none from credo"
      refute details_panel(%{tools: [:credo], list: []}) =~ "<table"

      html =
        render_component(&PanelComponents.details_panel/1, %{details: {:ok, @details}, unresolved: nil})

      assert html =~ "Tool findings"
    end

    test "the status panel lists the ingests" do
      status = %{
        status: %{status: :idle, file_count: 3},
        stats: nil,
        scans: [],
        ingests: [
          %{tool: :credo, findings: nil, run_at: nil},
          %{tool: :sobelow, findings: 15, run_at: ~U[2026-12-18 07:30:00Z]}
        ]
      }

      html = render_component(&PanelComponents.status_panel/1, %{status: status})
      assert html =~ "credo · sobelow 15 (18 Dec 07:30 UTC)"

      none = render_component(&PanelComponents.status_panel/1, %{status: Map.put(status, :ingests, [])})
      assert none =~ "none ingested"
    end
  end

  # The header names the running build, so a stale page or container shows it.
  test "the header shows the version and the build" do
    html =
      render_component(&PanelComponents.header/1, %{
        page: :graph,
        projects: [],
        project: nil,
        worker: :"worker@host",
        error: nil
      })

    assert html =~
             ~s|<span class="version">v#{Giulia.Version.version()} (build #{Giulia.Version.build()})</span>|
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
