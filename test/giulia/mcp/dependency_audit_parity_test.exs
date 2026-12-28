Code.require_file("../../support/audited_project.exs", __DIR__)

defmodule Giulia.MCP.DependencyAuditParityTest do
  @moduledoc """
  REST and MCP give the same dependency audit for every status and coverage,
  and only a request a person makes can accept a refused dump.
  """
  use ExUnit.Case, async: false

  import Giulia.Test.AuditedProject
  import Plug.Conn
  import Plug.Test

  alias Giulia.Advisories.Database
  alias Giulia.Context.Indexer
  alias Giulia.Daemon.Endpoint
  alias Giulia.MCP.Dispatch

  @moduletag capture_log: true

  # Scanned once, before it has a mix.exs, so no scan compiles it.
  setup_all do
    dir = Path.join(System.tmp_dir!(), "giulia_audit_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "GIULIA.md"), "# fixture\n")
    File.write!(Path.join(dir, "lib/a.ex"), "defmodule Audited.A do\nend\n")
    :scanning = Indexer.request_scan(dir, force: true)
    wait_until(fn -> match?(%{status: :idle, file_count: 1}, Indexer.status(dir)) end)

    on_exit(fn ->
      wait_until(fn -> Indexer.forget(dir) == :ok end)
      Giulia.Persistence.Writer.flush_now(dir)
      Giulia.Persistence.Store.close(dir)
      File.rm_rf!(dir)
    end)

    %{dir: dir}
  end

  setup do
    on_exit(&forget_database/0)
  end

  defp wait_until(fun, attempts \\ 500) do
    cond do
      fun.() -> :ok
      attempts > 0 -> Process.sleep(20) && wait_until(fun, attempts - 1)
      true -> flunk("condition never met")
    end
  end

  defp start_database(dir, hours) do
    pid = start_supervised!({Database, database(dir, hours)})
    # With old data the first check follows at once, and fails.
    if hours > 48,
      do: wait_until(fn -> match?({:ok, %{failure: %{}}}, Database.current()) end),
      else: :sys.get_state(pid)
  end

  defp rest(dir) do
    conn = :get |> conn("/api/knowledge/dependency_audit?path=#{dir}") |> Endpoint.call([])
    assert conn.status == 200, conn.resp_body
    Jason.decode!(conn.resp_body)
  end

  defp both(dir) do
    rest = rest(dir)
    assert {:ok, mcp} = Dispatch.Knowledge.dependency_audit(%{"path" => dir})
    assert rest == mcp |> Jason.encode!() |> Jason.decode!()
    rest
  end

  for {status, packages, hours} <- [
        {"vulnerable", "vulnerable", 1},
        {"clean", "clean", 1},
        {"unknown", "clean", 49},
        {"vulnerable", "vulnerable", 49}
      ],
      coverage <- ["full", "partial"] do
    @tag expected: {status, packages, hours, coverage}
    test "#{status}, #{coverage} coverage, checked #{hours} hours ago", context do
      %{dir: dir, expected: {status, packages, hours, coverage}} = context
      write(dir, packages, coverage)
      start_database(dir, hours)

      assert %{"status" => ^status, "coverage" => ^coverage} = audit = both(dir)
      stale = hours > 48
      assert audit["database"]["stale"] == stale

      assert Enum.map(audit["reasons"], & &1["reason"]) ==
               if(stale, do: ["stale_database"], else: [])

      assert length(audit["vulnerabilities"]) == if(packages == "vulnerable", do: 1, else: 0)
      assert length(audit["skipped"]) == if(coverage == "partial", do: 1, else: 0)
      assert Map.has_key?(audit, "schema_version")
    end
  end

  test "without a database both answer unknown", %{dir: dir} do
    write(dir, "vulnerable", "full")
    assert %{"status" => "unknown", "reasons" => [%{"reason" => "no_database"}]} = both(dir)
  end

  test "a missing path and an unscanned project are refused by both", %{dir: dir} do
    path = "/api/knowledge/dependency_audit"
    assert %{status: 400} = :get |> conn(path) |> Endpoint.call([])
    assert {:error, "Missing" <> _} = Dispatch.Knowledge.dependency_audit(%{})

    assert %{status: 409} = :get |> conn("#{path}?path=#{dir}_other") |> Endpoint.call([])
    assert {:error, message} = Dispatch.Knowledge.dependency_audit(%{"path" => dir <> "_other"})
    assert message =~ "/api/index/scan"
  end

  describe "POST /api/advisories/accept" do
    defp accept(body, headers \\ [{"content-type", "application/json"}]) do
      :post
      |> conn("/api/advisories/accept", body)
      |> then(
        &Enum.reduce(headers, &1, fn {name, value}, conn -> put_req_header(conn, name, value) end)
      )
      |> Endpoint.call([])
    end

    test "refuses what is not waiting, a bad body and a request from another site", %{dir: dir} do
      start_database(dir, 1)
      body = ~s({"etag": "x"})
      assert %{status: 409} = accept(body)
      assert %{status: 422} = accept(~s({"etag": 1}))
      assert %{status: 422} = accept(~s({"etag": "x", "force": true}))
      json = {"content-type", "application/json"}
      assert %{status: 403} = accept(body, [json, {"origin", "https://evil.example"}])
    end

    test "answers 409 on a node without a database" do
      assert %{status: 409, resp_body: body} = accept(~s({"etag": "x"}))
      assert body =~ "no advisory database"
    end

    test "is not offered over MCP or in discovery" do
      endpoints = for tool <- Giulia.MCP.ToolSchema.all_tools(), do: inspect(tool)
      refute Enum.any?(endpoints, &(&1 =~ "advisories_accept"))
      assert Enum.any?(endpoints, &(&1 =~ "knowledge_dependency_audit"))
    end
  end
end
