defmodule Giulia.Daemon.EnrichmentIngestApiTest do
  @moduledoc """
  `POST /api/index/enrichment` and the MCP `index_enrichment` tool ingest
  only into an indexed project: findings resolve to functions through the
  index, so an ingest into a project that is not indexed (never scanned,
  or not yet back in memory after a restart) is refused instead of
  attaching every finding to a module.
  """
  use ExUnit.Case, async: false

  import Plug.Test

  alias Giulia.Context.Indexer
  alias Giulia.Enrichment.Reader
  alias Giulia.MCP.Dispatch

  setup_all do
    project = tmp_project("indexed")

    File.write!(
      Path.join(project, "lib/a.ex"),
      "defmodule IngestApi.A do\n  def run, do: :ok\nend\n"
    )

    :ok = Indexer.scan(project, force: true)

    wait_until(fn ->
      match?(%{status: :idle, file_count: n} when n > 0, Indexer.status(project))
    end)

    on_exit(fn -> File.rm_rf!(project) end)
    %{project: project}
  end

  defp tmp_project(name) do
    project =
      Path.join(
        System.tmp_dir!(),
        "giulia_ingest_api_#{name}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(Path.join(project, "lib"))
    File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")
    project
  end

  # A Credo report as Credo writes it: the file path relative to the project.
  defp credo_payload(project) do
    payload = Path.join(project, "credo.json")

    issue = %{
      "category" => "refactor",
      "check" => "Credo.Check.Refactor.X",
      "filename" => "lib/a.ex",
      "line_no" => 2,
      "message" => "on run/0",
      "priority" => 5,
      "scope" => "IngestApi.A.run"
    }

    File.write!(payload, Jason.encode!(%{"issues" => [issue]}))
    payload
  end

  defp post_ingest(project, payload) do
    body = %{"tool" => "credo", "project" => project, "payload_path" => payload}

    conn =
      conn(:post, "/api/index/enrichment", Jason.encode!(body))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Giulia.Daemon.Endpoint.call(Giulia.Daemon.Endpoint.init([]))

    {conn.status, Jason.decode!(conn.resp_body)}
  end

  # Protects the fix: an indexed project gets its findings on functions.
  test "REST: an indexed project is ingested, findings on their function", %{project: p} do
    assert {200, %{"ingested" => 1}} = post_ingest(p, credo_payload(p))

    assert [%{message: "on run/0"}] =
             Reader.fetch_for_mfa(p, "IngestApi.A.run/0")[:credo]
  end

  # Protects the fix: no ingest into a project with no index; the
  # response says what to do instead.
  test "REST: a project that was never scanned is refused with 409" do
    project = tmp_project("unscanned")
    on_exit(fn -> File.rm_rf!(project) end)

    assert {409, %{"state" => "not_indexed", "hint" => hint}} =
             post_ingest(project, credo_payload(project))

    assert hint =~ "POST /api/index/scan"
    assert Reader.ingests(project) == []
  end

  test "REST: input errors are still 422 before readiness is checked" do
    assert {422, %{"error" => "Missing or invalid :project" <> _}} =
             post_ingest("/nonexistent/giulia_ingest_api", "/tmp/x.json")
  end

  test "MCP: the same refusal, as an error message with the hint" do
    project = tmp_project("unscanned_mcp")
    on_exit(fn -> File.rm_rf!(project) end)

    args = %{"tool" => "credo", "project" => project, "payload_path" => credo_payload(project)}

    assert {:error, message} = Dispatch.Index.enrichment(args)
    assert message =~ "POST /api/index/scan"
  end

  test "MCP: an indexed project is ingested", %{project: p} do
    args = %{"tool" => "credo", "project" => p, "payload_path" => credo_payload(p)}
    assert {:ok, %{ingested: 1, tool: :credo}} = Dispatch.Index.enrichment(args)
  end

  defp wait_until(fun, attempts \\ 200) do
    cond do
      fun.() -> :ok
      attempts > 0 -> Process.sleep(100) && wait_until(fun, attempts - 1)
      true -> flunk("condition not met")
    end
  end
end
