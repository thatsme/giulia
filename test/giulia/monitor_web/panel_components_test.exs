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

    assert html =~ ~r/class="warn">\s*Scan in progress/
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
             ~r/class="error">\s*X is not in the graph/

    refute graph_panel(%{error: nil}) =~ ~r/class="(warn|error)"/
  end

  test "a completed scan shows its time when there is no error" do
    html = graph_panel(%{error: nil, ready_at: ~U[2026-12-16 10:11:12Z]})
    assert html =~ "Scan completed at 10:11:12"
  end
end
