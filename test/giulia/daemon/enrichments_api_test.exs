defmodule Giulia.Daemon.EnrichmentsApiTest do
  @moduledoc """
  External-tool findings over REST and MCP: a module's findings with or
  without its functions (`include_functions`), and the ingests listed in
  the index status.
  """
  use ExUnit.Case, async: false

  import Plug.Test

  alias Giulia.Context.Indexer
  alias Giulia.Enrichment.Writer
  alias Giulia.MCP.Dispatch

  setup_all do
    project = Path.join(System.tmp_dir!(), "giulia_enrich_api_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(project, "lib"))
    File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")
    File.write!(Path.join(project, "lib/a.ex"), "defmodule EnrichApi.A do\n  def run, do: :ok\nend\n")

    :ok = Indexer.scan(project, force: true)
    wait_until(fn -> match?(%{status: :idle, file_count: n} when n > 0, Indexer.status(project)) end)

    finding = fn scope, function, message ->
      %{
        scope: scope,
        module: "EnrichApi.A",
        function: function,
        arity: 0,
        severity: :warning,
        check: "uncovered",
        message: message,
        line: 2
      }
    end

    {:ok, _} =
      Writer.replace_for(:coverage, project, [
        finding.(:module, nil, "on the module"),
        finding.(:function, "run", "on run/0")
      ])

    on_exit(fn -> File.rm_rf!(project) end)
    %{project: project}
  end

  defp get_json(url) do
    conn = conn(:get, url) |> Giulia.Daemon.Endpoint.call(Giulia.Daemon.Endpoint.init([]))
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  defp messages(findings), do: findings |> Enum.map(& &1["message"]) |> Enum.sort()

  # Protects: a module's view can include its functions' findings, which
  # the report's coverage section reads per hub module.
  test "REST: module findings, with and without its functions", %{project: p} do
    {200, %{"findings" => %{"coverage" => own}}} =
      get_json("/api/intelligence/enrichments?path=#{p}&module=EnrichApi.A")

    assert messages(own) == ["on the module"]

    {200, %{"findings" => %{"coverage" => all}}} =
      get_json("/api/intelligence/enrichments?path=#{p}&module=EnrichApi.A&include_functions=true")

    assert messages(all) == ["on run/0", "on the module"]

    {200, %{"findings" => %{"coverage" => same}}} =
      get_json("/api/intelligence/enrichments?path=#{p}&module=EnrichApi.A&include_functions=no")

    assert messages(same) == ["on the module"]
  end

  test "MCP: the same option, as a boolean or a string", %{project: p} do
    args = %{"path" => p, "module" => "EnrichApi.A"}

    assert {:ok, %{findings: %{coverage: [_]}}} = Dispatch.Intelligence.enrichments(args)

    for flag <- [true, "true"] do
      assert {:ok, %{findings: %{coverage: [_, _]}}} =
               Dispatch.Intelligence.enrichments(Map.put(args, "include_functions", flag))
    end
  end

  test "the index status lists the ingests with their counts per check", %{project: p} do
    {200, status} = get_json("/api/index/status?path=#{p}")

    assert [%{"tool" => "coverage", "findings" => 2, "by_check" => %{"uncovered" => 2}} = ingest] =
             status["enrichments"]

    assert {:ok, _, _} = DateTime.from_iso8601(ingest["run_at"])
  end

  test "neither mfa nor module is still a 400", %{project: p} do
    assert {400, %{"error" => _}} =
             get_json("/api/intelligence/enrichments?path=#{p}&include_functions=true")
  end

  defp wait_until(fun, attempts \\ 200) do
    cond do
      fun.() -> :ok
      attempts > 0 -> Process.sleep(100) && wait_until(fun, attempts - 1)
      true -> flunk("condition not met")
    end
  end
end
