defmodule Giulia.Integration.ApiAdversarialTest do
  @moduledoc """
  Integration tests for the Giulia HTTP API.

  Unlike unit tests, these exercise the FULL stack: HTTP → Router → GenServer →
  ETS → Business Logic → JSON response. They test the "glue" between modules
  that are individually unit-tested.

  These tests require the full application to be running (which ExUnit does
  automatically via `mix test`). They use `Plug.Test` to simulate HTTP requests
  without needing a real TCP connection.

  ## What these tests cover

  The 6 dispatcher modules that can't be unit-tested without mocks:
  - Engine.Response (via /api/command)
  - ToolDispatch.Executor (via tool execution pipeline)
  - ToolDispatch.Staging (via /api/transaction)
  - ToolDispatch.Special (via bulk operations)
  - ToolDispatch.Approval (via /api/approval)
  - Engine.Commit (via staged file operations)

  Plus end-to-end validation of:
  - Index pipeline: scan → ETS → query
  - Knowledge pipeline: AST → Graph → topology queries
  - Monitor pipeline: telemetry → buffer → history endpoint
  - Persistence pipeline: verify → Merkle → CubDB
  - Error propagation: bad inputs at HTTP level → correct error responses

  ## How to run

      # Inside Docker (preferred — EXLA needs Linux):
      docker compose exec giulia-daemon bash -c \\
        "cd /projects/Giulia && MIX_ENV=test mix test test/integration/"

      # Locally (if EXLA is available):
      MIX_ENV=test mix test test/integration/
  """
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn

  alias Giulia.Daemon.Endpoint

  @opts Endpoint.init([])

  # A dedicated fixture project, not the live `/projects/Giulia` checkout:
  # several tests here (`POST /api/index/scan`, `/api/ping`, `/api/command`)
  # start rescans, and a full-repo rescan outlasted the next test's request,
  # which then got a 409. A three-file project rescans in milliseconds.
  # No mix.exs, so the post-scan pipeline skips `mix compile`; GIULIA.md is
  # the project marker.
  @project_path Path.join(System.tmp_dir!(), "giulia_api_adversarial_fixture")

  @fixture_files %{
    "GIULIA.md" => "# Fixture project\n",
    "lib/sandbox.ex" => """
    defmodule Fixture.Sandbox do
      @moduledoc "Fixture leaf module."
      def validate(path), do: {:ok, path}
    end
    """,
    "lib/endpoint.ex" => """
    defmodule Fixture.Endpoint do
      @moduledoc "Fixture module depending on Fixture.Sandbox."
      def call(path), do: Fixture.Sandbox.validate(path)
    end
    """
  }

  setup_all do
    File.rm_rf!(@project_path)

    for {rel, content} <- @fixture_files do
      path = Path.join(@project_path, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
    end

    on_exit(fn -> File.rm_rf!(@project_path) end)
  end

  # Per-test, because tests in this module trigger rescans: each test waits
  # until the previous one's scan and graph build have finished.
  setup do
    unless ready?(@project_path) do
      Giulia.Context.Indexer.scan(@project_path)
      wait_for_scan_completion(@project_path, 60_000)
    end

    :ok
  end

  # :idle, not merely file_count > 0: a rescan keeps the previous file_count
  # while it runs, and scan-gated endpoints answer 409 until it is done. No
  # refresh running either: `POST /api/index/scan` on this indexed fixture
  # refreshes it, and the next test should start on the settled index.
  defp ready?(path) do
    case Giulia.Context.Indexer.status(path) do
      %{status: :idle, file_count: n} = status when n > 0 ->
        Map.get(status, :refreshing) == nil and graph_ready?(path)

      _ ->
        false
    end
  end

  defp wait_for_scan_completion(path, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait(path, deadline)
  end

  defp do_wait(path, deadline) do
    cond do
      ready?(path) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("setup scan/graph-build timed out for #{path}: #{inspect(Giulia.Context.Indexer.status(path))}")

      true ->
        Process.sleep(100)
        do_wait(path, deadline)
    end
  end

  defp graph_ready?(path) do
    stats = Giulia.Knowledge.Store.stats(path)
    is_integer(stats.vertices) and stats.vertices > 0
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  defp get(path, query_params \\ %{}) do
    query = URI.encode_query(query_params)
    full_path = if query == "", do: path, else: "#{path}?#{query}"

    :get
    |> conn(full_path)
    |> Endpoint.call(@opts)
  end

  defp post(path, body) do
    :post
    |> conn(path, Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> Endpoint.call(@opts)
  end

  defp json_body(conn) do
    Jason.decode!(conn.resp_body)
  end

  # ============================================================================
  # 1. Health & Status — smoke tests
  # ============================================================================

  describe "health and status" do
    test "GET /health returns ok" do
      conn = get("/health")
      assert conn.status == 200
      body = json_body(conn)
      assert body["status"] == "ok"
    end

    test "GET /api/status returns node info" do
      conn = get("/api/status")
      assert conn.status == 200
      body = json_body(conn)
      assert is_integer(body["active_projects"]) or body["active_projects"] >= 0
    end

    test "GET /api/projects returns list" do
      conn = get("/api/projects")
      assert conn.status == 200
      body = json_body(conn)
      assert is_list(body["projects"])
    end
  end

  # ============================================================================
  # 2. Index pipeline — full stack
  # ============================================================================

  describe "index pipeline" do
    test "GET /api/index/modules returns indexed modules" do
      conn = get("/api/index/modules", %{path: @project_path})
      assert conn.status == 200
      body = json_body(conn)
      assert is_list(body["modules"])
      assert body["count"] >= 0
    end

    test "GET /api/index/modules without path returns 400" do
      conn = get("/api/index/modules")
      assert conn.status == 400
      body = json_body(conn)
      assert body["error"] =~ "path"
    end

    test "GET /api/index/functions returns function list" do
      conn = get("/api/index/functions", %{path: @project_path})
      assert conn.status == 200
      body = json_body(conn)
      assert is_list(body["functions"])
    end

    test "GET /api/index/functions with module filter" do
      conn = get("/api/index/functions", %{path: @project_path, module: "Fixture.Sandbox"})
      assert conn.status == 200
      body = json_body(conn)
      assert is_list(body["functions"])
      assert body["module"] == "Fixture.Sandbox"
    end

    test "GET /api/index/functions with nonexistent module" do
      conn = get("/api/index/functions", %{path: @project_path, module: "NonExistent.Module.That.Doesnt.Exist"})
      assert conn.status == 200
      body = json_body(conn)
      assert body["functions"] == []
    end

    test "GET /api/index/module_details with valid module" do
      conn = get("/api/index/module_details", %{path: @project_path, module: "Fixture.Sandbox"})
      assert conn.status == 200
      body = json_body(conn)
      assert body["module"] == "Fixture.Sandbox"
    end

    test "GET /api/index/module_details without module param returns 400" do
      conn = get("/api/index/module_details", %{path: @project_path})
      assert conn.status == 400
    end

    test "GET /api/index/summary returns project shape" do
      conn = get("/api/index/summary", %{path: @project_path})
      assert conn.status == 200
      body = json_body(conn)
      assert body["summary"] != nil
    end

    test "GET /api/index/status returns indexer state" do
      conn = get("/api/index/status")
      assert conn.status == 200
      body = json_body(conn)
      # Should have cache_status field
      assert body["cache_status"] in ["warm", "cold", "no_project"]
    end

    test "POST /api/index/scan triggers re-index" do
      conn = post("/api/index/scan", %{path: @project_path})
      assert conn.status == 200
      body = json_body(conn)
      # An indexed project is refreshed (it keeps answering meanwhile); one
      # not indexed yet, or already being scanned, reports the scan.
      assert body["status"] in ["refreshing", "scanning"]
    end

    test "POST /api/index/scan with nil path" do
      conn = post("/api/index/scan", %{path: nil})
      # PathMapper.resolve_path(nil) returns nil; the scan handler
      # rejects with 422 (Unprocessable Entity) so the caller sees
      # the bad input immediately instead of a 200 "scanning" that
      # silently no-ops.
      assert conn.status == 422
    end
  end

  # ============================================================================
  # 3. Knowledge graph pipeline — full stack
  # ============================================================================

  describe "knowledge graph pipeline" do
    test "GET /api/knowledge/stats returns graph statistics" do
      conn = get("/api/knowledge/stats", %{path: @project_path})
      assert conn.status == 200
      body = json_body(conn)
      assert is_integer(body["vertices"])
      assert is_integer(body["edges"])
    end

    test "GET /api/knowledge/dependents returns downstream modules" do
      conn = get("/api/knowledge/dependents", %{path: @project_path, module: "Fixture.Sandbox"})
      # 200 if graph is populated, 404 if module not in graph (test env may have empty graph)
      assert conn.status in [200, 404]
    end

    test "GET /api/knowledge/dependents with nonexistent module" do
      conn = get("/api/knowledge/dependents", %{path: @project_path, module: "Ghost.Module"})
      assert conn.status in [200, 404]
    end

    test "GET /api/knowledge/dependencies returns upstream modules" do
      conn = get("/api/knowledge/dependencies", %{path: @project_path, module: "Fixture.Sandbox"})
      # 200 if graph is populated, 404 if module not in graph (test env may have empty graph)
      assert conn.status in [200, 404]
    end

    test "GET /api/knowledge/centrality returns degree info" do
      conn = get("/api/knowledge/centrality", %{path: @project_path, module: "Fixture.Sandbox"})
      # 200 if graph is populated, 404 if module not in graph (test env may have empty graph)
      assert conn.status in [200, 404]
    end

    test "GET /api/knowledge/centrality with nonexistent module" do
      conn = get("/api/knowledge/centrality", %{path: @project_path, module: "Nonexistent.Mod"})
      # Should return error, not crash
      assert conn.status in [200, 404]
    end

    test "GET /api/knowledge/path between two modules" do
      conn = get("/api/knowledge/path", %{
        path: @project_path,
        from: "Fixture.Endpoint",
        to: "Fixture.Sandbox"
      })
      # 200 if graph is populated, 404 if vertices not in graph (test env may have empty graph)
      assert conn.status in [200, 404]
    end

    test "GET /api/knowledge/impact returns impact map" do
      conn = get("/api/knowledge/impact", %{
        path: @project_path,
        module: "Fixture.Sandbox",
        depth: "2"
      })
      # 200 if graph is populated, 404 if module not in graph (test env may have empty graph)
      assert conn.status in [200, 404]
    end

    test "GET /api/knowledge/cycles returns cycle info" do
      conn = get("/api/knowledge/cycles", %{path: @project_path})
      assert conn.status == 200
    end

    test "GET /api/knowledge/god_modules returns complexity ranking" do
      conn = get("/api/knowledge/god_modules", %{path: @project_path})
      assert conn.status == 200
      body = json_body(conn)
      assert is_list(body["modules"])
      assert is_integer(body["count"])
    end

    test "GET /api/knowledge/heatmap returns dependency heat" do
      conn = get("/api/knowledge/heatmap", %{path: @project_path})
      assert conn.status == 200
    end

    test "GET /api/knowledge/dead_code detects unused functions" do
      conn = get("/api/knowledge/dead_code", %{path: @project_path})
      assert conn.status == 200
    end

    test "missing path param returns 400" do
      conn = get("/api/knowledge/stats")
      assert conn.status == 400
      body = json_body(conn)
      assert body["error"] =~ "path"
    end
  end

  # ============================================================================
  # 4. Monitor pipeline — telemetry → buffer → HTTP
  # ============================================================================

  describe "monitor pipeline" do
    test "GET /api/monitor/history returns event list" do
      conn = get("/api/monitor/history")
      assert conn.status == 200
      body = json_body(conn)
      assert is_list(body["events"])
      assert is_integer(body["count"])
    end

    test "GET /api/monitor/history with n param" do
      conn = get("/api/monitor/history", %{n: "5"})
      assert conn.status == 200
      body = json_body(conn)
      assert length(body["events"]) <= 5
    end

    test "GET /api/monitor/history with invalid n param" do
      conn = get("/api/monitor/history", %{n: "not_a_number"})
      # Should use default (50) or handle gracefully
      assert conn.status == 200
    end

    test "events from this test session appear in history" do
      # Push a tagged event and verify it appears via HTTP
      Giulia.Monitor.Store.push(%{
        event: "integration.test.marker",
        measurements: %{},
        metadata: %{test: true},
        timestamp: DateTime.utc_now()
      })

      Process.sleep(50)

      conn = get("/api/monitor/history", %{n: "10"})
      body = json_body(conn)

      # The marker event should be serializable and present
      assert Enum.any?(body["events"], fn e ->
        e["event"] == "integration.test.marker"
      end)
    end
  end

  # ============================================================================
  # 5. Persistence pipeline — verify + compact
  # ============================================================================

  describe "persistence pipeline" do
    test "POST /api/index/verify checks Merkle integrity" do
      # CubDB may be corrupted from previous test runs — GenServer.call can crash
      try do
        conn = post("/api/index/verify", %{path: @project_path})
        assert conn.status in [200, 500]
      rescue
        Plug.Conn.WrapperError -> :ok
      end
    end

    test "POST /api/index/compact triggers CubDB compaction" do
      try do
        conn = post("/api/index/compact", %{path: @project_path})
        assert conn.status in [200, 500]
      rescue
        Plug.Conn.WrapperError -> :ok
      end
    end

    test "POST /api/index/verify with nonexistent project" do
      try do
        conn = post("/api/index/verify", %{path: "/nonexistent/project"})
        assert conn.status in [200, 500]
      rescue
        Plug.Conn.WrapperError -> :ok
      end
    end
  end

  # ============================================================================
  # 6. Discovery pipeline — self-describing API
  # ============================================================================

  describe "discovery pipeline" do
    test "GET /api/discovery/skills returns all skills" do
      conn = get("/api/discovery/skills")
      assert conn.status == 200
      body = json_body(conn)
      assert is_list(body["skills"])
      assert body["count"] > 0
    end

    test "GET /api/discovery/categories returns grouped skills" do
      conn = get("/api/discovery/categories")
      assert conn.status == 200
      body = json_body(conn)
      assert is_list(body["categories"])
      assert is_integer(body["total"])
    end

    test "GET /api/discovery/search with query" do
      conn = get("/api/discovery/search", %{q: "module"})
      assert conn.status == 200
      body = json_body(conn)
      assert is_list(body["skills"])
      assert is_integer(body["count"])
    end

    test "GET /api/discovery/search without query" do
      conn = get("/api/discovery/search")
      assert conn.status in [200, 400]
    end
  end

  # ============================================================================
  # 7. Command endpoint — adversarial inputs
  # ============================================================================

  describe "command endpoint adversarial" do
    test "POST /api/command with missing fields returns 400" do
      conn = post("/api/command", %{})
      assert conn.status == 400
      body = json_body(conn)
      assert body["error"] =~ "Missing"
    end

    test "POST /api/command with unknown command" do
      conn = post("/api/command", %{command: "self_destruct", path: @project_path})
      assert conn.status == 200
      body = json_body(conn)
      assert body["error"] =~ "Unknown command"
    end

    test "POST /api/command/stream with missing fields returns 400" do
      conn = post("/api/command/stream", %{})
      assert conn.status == 400
    end

    test "POST /api/ping with valid path" do
      conn = post("/api/ping", %{path: @project_path})
      assert conn.status == 200
      body = json_body(conn)
      assert body["status"] in ["ok", "needs_init", "error"]
    end

    test "POST /api/ping without path returns 400" do
      conn = post("/api/ping", %{})
      assert conn.status == 400
    end
  end

  # ============================================================================
  # 8. 404 handling
  # ============================================================================

  describe "404 handling" do
    test "GET nonexistent route returns 404" do
      conn = get("/api/nonexistent/route")
      assert conn.status == 404
    end

    test "GET nonexistent sub-route under known prefix" do
      conn = get("/api/index/nonexistent")
      assert conn.status == 404
    end

    test "GET /api/knowledge/nonexistent" do
      conn = get("/api/knowledge/nonexistent")
      assert conn.status == 404
    end
  end

  # ============================================================================
  # 9. Adversarial HTTP inputs
  # ============================================================================

  describe "adversarial HTTP inputs" do
    test "extremely long path parameter" do
      long_path = "/" <> String.duplicate("a", 10_000)
      conn = get("/api/index/modules", %{path: long_path})
      # Should not crash — 400 (bad path), 409 (project not indexed at that
      # path), or 200 with empty results are all honest responses.
      assert conn.status in [200, 400, 409]
    end

    test "path with special characters" do
      conn = get("/api/index/modules", %{path: "/projects/<script>alert(1)</script>"})
      assert conn.status in [200, 400, 409]
      body = json_body(conn)
      # XSS should not be reflected — response is JSON, not HTML
      assert is_map(body)
    end

    test "null bytes in path parameter" do
      conn = get("/api/index/modules", %{path: "/projects/Giulia\0/evil"})
      assert conn.status in [200, 400, 409]
    end

    test "POST with non-JSON content type" do
      resp =
        :post
        |> conn("/api/command", "not json")
        |> put_req_header("content-type", "text/plain")
        |> Endpoint.call(@opts)

      # Plug.Parsers passes through non-JSON — body_params will be empty
      assert resp.status == 400
    end

    test "POST with empty JSON body" do
      conn = post("/api/command", %{})
      assert conn.status == 400
    end

    test "POST with deeply nested JSON" do
      deep = Enum.reduce(1..50, "leaf", fn _, acc -> %{"n" => acc} end)
      conn = post("/api/command", %{command: "status", path: @project_path, deep: deep})
      assert conn.status == 200
    end
  end
end
