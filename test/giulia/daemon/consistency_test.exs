defmodule Giulia.Daemon.ConsistencyTest do
  @moduledoc """
  An answer that reads a project's index comes from one consistent index:
  a request whose index changed while it ran is run again (REST and MCP),
  answers 409 if the index keeps changing, and requests that change state
  or answer non-2xx are never run twice. A project that is not ready (being
  scanned) is not guarded: its status must answer throughout a scan.
  """
  use ExUnit.Case, async: false

  import Plug.Test

  alias Giulia.Context.{Generation, Indexer}
  alias Giulia.Daemon.Consistency

  # The guard applies to a ready project: an indexed one.
  setup do
    project =
      Path.join(System.tmp_dir!(), "giulia_consistency_#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(project, "lib"))
    File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")
    File.write!(Path.join(project, "lib/a.ex"), "defmodule Cs.A do\nend\n")
    :scanning = Indexer.request_scan(project, force: true)

    wait_until(fn ->
      match?(%{status: :idle, file_count: n} when n > 0, Indexer.status(project))
    end)

    counter = :counters.new(1, [])

    on_exit(fn ->
      # Leave the generation even for any later reader of this path.
      if rem(Generation.current(project), 2) == 1, do: Generation.advance(project)
      wait_until(fn -> Indexer.status(project).status not in [:scanning, :building] end)
      File.rm_rf!(project)
    end)

    %{project: project, counter: counter}
  end

  defp wait_until(fun, attempts \\ 500) do
    cond do
      fun.() -> :ok
      attempts > 0 -> Process.sleep(20) && wait_until(fun, attempts - 1)
      true -> flunk("condition never met")
    end
  end

  defp request(method, path, project) do
    method
    |> conn("#{path}?path=#{project}")
    |> Plug.Conn.fetch_query_params()
  end

  # A handler that runs `during` on its n-th run before answering `status`.
  defp handler(counter, status, during) do
    fn conn ->
      :counters.add(counter, 1, 1)
      during.(:counters.get(counter, 1))
      Plug.Conn.send_resp(conn, status, "run #{:counters.get(counter, 1)}")
    end
  end

  # A complete change of the index (odd, then even again).
  defp change_index(project) do
    Generation.advance(project)
    Generation.advance(project)
  end

  describe "guarded?/1" do
    test "GET and the read-only POSTs are guarded; state-changing requests are not" do
      assert Consistency.guarded?("GET /api/knowledge/stats")
      assert Consistency.guarded?("POST /api/plan/validate")
      assert Consistency.guarded?("POST /api/briefing/preflight")
      assert Consistency.guarded?("POST /api/knowledge/pre_impact_check")
      refute Consistency.guarded?("POST /api/index/scan")
      refute Consistency.guarded?("POST /api/index/enrichment")
      refute Consistency.guarded?("POST /api/monitor/observe/start")
      refute Consistency.guarded?("")
    end
  end

  describe "REST" do
    # Protects R6: an answer computed across a change of the index is not
    # sent; the request runs again and answers from the new index.
    test "a request whose index changed while it ran is run again", ctx do
      run = handler(ctx.counter, 200, fn n -> if n == 1, do: change_index(ctx.project) end)

      conn = Consistency.call(request(:get, "/api/knowledge/stats", ctx.project), run)

      assert conn.status == 200
      assert conn.resp_body == "run 2"
    end

    test "an index that keeps changing ends in 409 after 3 runs", ctx do
      run = handler(ctx.counter, 200, fn _n -> change_index(ctx.project) end)

      conn = Consistency.call(request(:get, "/api/knowledge/stats", ctx.project), run)

      assert conn.status == 409
      assert :counters.get(ctx.counter, 1) == 3
      assert %{"error" => error, "hint" => _} = Jason.decode!(conn.resp_body)
      assert error =~ "changed during the request"
    end

    # Protects: a non-2xx answer carries no index data (the "scan in
    # progress" 409 itself) and is sent as is.
    test "a non-2xx answer is sent even if the index changed", ctx do
      run = handler(ctx.counter, 409, fn _n -> change_index(ctx.project) end)

      conn = Consistency.call(request(:get, "/api/knowledge/stats", ctx.project), run)

      assert conn.status == 409
      assert :counters.get(ctx.counter, 1) == 1
    end

    # Protects: a request that changes state (a scan request changes the
    # index itself) is never run twice.
    test "a state-changing request runs once", ctx do
      run = handler(ctx.counter, 200, fn _n -> change_index(ctx.project) end)

      conn = Consistency.call(request(:post, "/api/index/scan", ctx.project), run)

      assert conn.status == 200
      assert :counters.get(ctx.counter, 1) == 1
    end

    test "a request without a project runs once", ctx do
      run = handler(ctx.counter, 200, fn _n -> :ok end)

      conn =
        Consistency.call(Plug.Conn.fetch_query_params(conn(:get, "/api/discovery/skills")), run)

      assert conn.status == 200
      assert :counters.get(ctx.counter, 1) == 1
    end

    # Protects the wiring: every sub-router goes through the guard. An index
    # left in the middle of a change never yields a 2xx answer.
    @tag timeout: 30_000
    # Protects the status poll: a project being scanned keeps its
    # generation odd for the whole scan; its answers are not held back.
    test "a project that is not ready is not guarded", ctx do
      never_indexed = Path.join(ctx.project, "never_indexed")
      Generation.advance(never_indexed)
      run = handler(ctx.counter, 200, fn _n -> :ok end)

      conn = Consistency.call(request(:get, "/api/index/status", never_indexed), run)

      assert conn.status == 200
      assert :counters.get(ctx.counter, 1) == 1
      Generation.advance(never_indexed)
    end

    # Protects the transition: a request that started at idle and saw a scan
    # begin is refused once, then answered unguarded as during any scan.
    test "a request across the start of a scan runs again, unguarded", ctx do
      run =
        handler(ctx.counter, 200, fn n ->
          if n == 1, do: :scanning = Indexer.request_scan(ctx.project, force: true)
        end)

      conn = Consistency.call(request(:get, "/api/index/status", ctx.project), run)

      assert conn.status == 200
      assert conn.resp_body == "run 2"
    end

    test "sub-routers are guarded", ctx do
      Generation.advance(ctx.project)

      conn =
        :get
        |> conn("/api/discovery/report_rules?path=#{ctx.project}")
        |> Giulia.Daemon.Endpoint.call(Giulia.Daemon.Endpoint.init([]))

      assert conn.status == 409
      assert Jason.decode!(conn.resp_body)["error"] =~ "changed during the request"
    end
  end

  describe "MCP" do
    test "a tool call whose index changed while it ran is run again", ctx do
      fun = fn ->
        :counters.add(ctx.counter, 1, 1)
        if :counters.get(ctx.counter, 1) == 1, do: change_index(ctx.project)
        {:ok, %{run: :counters.get(ctx.counter, 1)}}
      end

      assert {:ok, %{run: 2}} =
               Consistency.run_tool("GET /api/knowledge/stats", %{"path" => ctx.project}, fun)
    end

    test "an index that keeps changing ends in an error after 3 runs", ctx do
      fun = fn ->
        :counters.add(ctx.counter, 1, 1)
        change_index(ctx.project)
        {:ok, :answer}
      end

      assert {:error, message} =
               Consistency.run_tool("GET /api/knowledge/stats", %{"path" => ctx.project}, fun)

      assert message =~ "changed during the request"
      assert :counters.get(ctx.counter, 1) == 3
    end

    test "errors, state-changing tools and unknown tools run once", ctx do
      once = fn result ->
        fn ->
          :counters.add(ctx.counter, 1, 1)
          change_index(ctx.project)
          result
        end
      end

      args = %{"path" => ctx.project}

      assert {:error, "x"} =
               Consistency.run_tool("GET /api/knowledge/stats", args, once.({:error, "x"}))

      assert {:ok, 1} = Consistency.run_tool("POST /api/index/scan", args, once.({:ok, 1}))
      assert {:ok, 2} = Consistency.run_tool(nil, args, once.({:ok, 2}))
      assert {:ok, 3} = Consistency.run_tool("GET /api/knowledge/stats", %{}, once.({:ok, 3}))
      assert :counters.get(ctx.counter, 1) == 4
    end

    test "a tool call for a project that is not ready runs once", ctx do
      never_indexed = Path.join(ctx.project, "never_indexed")
      Generation.advance(never_indexed)

      fun = fn ->
        :counters.add(ctx.counter, 1, 1)
        {:ok, :status}
      end

      assert {:ok, :status} =
               Consistency.run_tool("GET /api/index/status", %{"path" => never_indexed}, fun)

      assert :counters.get(ctx.counter, 1) == 1
      Generation.advance(never_indexed)
    end

    test "every MCP tool maps back to its endpoint" do
      for tool <- Giulia.MCP.ToolSchema.all_tools() do
        assert is_binary(Giulia.MCP.ToolSchema.endpoint_for(tool.name)), tool.name
      end

      assert Giulia.MCP.ToolSchema.endpoint_for("no_such_tool") == nil
    end
  end
end
