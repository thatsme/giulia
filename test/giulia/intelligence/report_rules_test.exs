defmodule Giulia.Intelligence.ReportRulesTest do
  @moduledoc """
  The report rules are served from the daemon's own embedded copy, or from
  an analysed project's own `docs/REPORT_RULES.md`, by both report_rules
  endpoints and their MCP tools — never from a hard-coded mount path.
  """
  use ExUnit.Case, async: true

  import Plug.Test

  alias Giulia.Intelligence.ReportRules

  @moduletag :tmp_dir

  defp get(path) do
    conn(:get, path) |> Giulia.Daemon.Endpoint.call(Giulia.Daemon.Endpoint.init([]))
  end

  defp project_with_rules(dir, text) do
    File.mkdir_p!(Path.join(dir, "docs"))
    File.write!(Path.join([dir, "docs", "REPORT_RULES.md"]), text)
    dir
  end

  test "the embedded copy is the daemon's REPORT_RULES.md" do
    assert ReportRules.bundled() =~ "# Giulia Analysis Report"
  end

  describe "content/1" do
    test "a project's own copy takes precedence", %{tmp_dir: dir} do
      project = project_with_rules(dir, "# Project rules\n")
      assert ReportRules.content(project) == "# Project rules\n"
    end

    test "a project without a copy, nil or an empty path get the embedded copy", %{tmp_dir: dir} do
      for project <- [dir, nil, ""] do
        assert ReportRules.content(project) == ReportRules.bundled()
      end
    end
  end

  # Protects: GET /api/intelligence/report_rules looked in priv/ and the
  # build folder, where the file never is, and always answered 404.
  test "GET /api/intelligence/report_rules answers 200 with the rules" do
    conn = get("/api/intelligence/report_rules")

    assert conn.status == 200
    assert %{"rules" => rules, "format" => "markdown"} = Jason.decode!(conn.resp_body)
    assert rules == ReportRules.bundled()
  end

  test "GET /api/discovery/report_rules uses the project's copy, else the embedded one",
       %{tmp_dir: dir} do
    project = project_with_rules(Path.join(dir, "with"), "# Project rules\n")

    body = Jason.decode!(get("/api/discovery/report_rules?path=#{project}").resp_body)
    assert %{"content" => "# Project rules\n", "local_path" => local} = body
    assert local == Path.join([project, "docs", "REPORT_RULES.md"])

    body = Jason.decode!(get("/api/discovery/report_rules").resp_body)
    assert %{"content" => content, "local_path" => nil} = body
    assert content == ReportRules.bundled()
  end

  # Protects: the route reads `path`, so its @skill (and the MCP tool
  # schema generated from it) must declare it.
  test "discovery/report_rules declares its optional path parameter" do
    skill =
      Enum.find(
        Giulia.Daemon.Routers.Discovery.__skills__(),
        &(&1.endpoint == "GET /api/discovery/report_rules")
      )

    assert %{path: %{required: false, in: "query"}} = skill.params
  end

  test "the MCP tools return the same rules", %{tmp_dir: dir} do
    project = project_with_rules(dir, "# Project rules\n")

    assert {:ok, %{content: "# Project rules\n"}} =
             Giulia.MCP.Dispatch.Discovery.report_rules(%{"path" => project})

    assert {:ok, %{content: content}} = Giulia.MCP.Dispatch.Intelligence.report_rules(%{})
    assert content == ReportRules.bundled()
  end
end
