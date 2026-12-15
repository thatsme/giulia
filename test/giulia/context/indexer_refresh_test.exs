defmodule Giulia.Context.IndexerRefreshTest do
  @moduledoc """
  A non-forced scan of an indexed project is a refresh: the project keeps
  answering from its current index (no 409) until the refresh writes its
  result as one change of the index generation. A refresh that fails
  before writing leaves the index intact; one that dies while writing
  leads to a forced scan; an answer is never computed across the write.
  """
  use ExUnit.Case, async: false

  import Plug.Test

  alias Giulia.Context.{Freshness, Generation, Indexer, Store}

  setup do
    project =
      Path.join(System.tmp_dir!(), "giulia_refresh_#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(project, "lib"))
    File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")
    File.write!(Path.join(project, "lib/a.ex"), "defmodule Rf.A do\nend\n")
    File.write!(Path.join(project, "lib/b.ex"), "defmodule Rf.B do\nend\n")
    knowledge = Process.whereis(Giulia.Knowledge.Store)

    on_exit(fn ->
      :sys.resume(knowledge)
      File.rmdir(Indexer.compile_lock_path(project))

      wait_until(fn ->
        status = Indexer.status(project)
        status.status not in [:scanning, :building] and status[:refreshing] == nil
      end)

      File.rm_rf!(project)
      File.rm_rf!(Indexer.giulia_build_path(project))
      File.rm_rf!(Indexer.giulia_deps_path(project))
    end)

    %{project: project, knowledge: knowledge}
  end

  defp index(project) do
    assert :scanning = Indexer.request_scan(project, force: true)

    wait_until(fn ->
      match?(%{status: :idle, file_count: n} when n > 0, Indexer.status(project))
    end)
  end

  defp modules(project) do
    project
    |> Store.all_asts()
    |> Enum.flat_map(fn {_file, ast} -> Enum.map(ast.modules, & &1.name) end)
    |> Enum.sort()
  end

  defp refresh_done?(project), do: Indexer.status(project)[:refreshing] == nil

  # A mix.exs makes the refresh compile, so it can be held at the compile
  # lock, as another node's compile of the project would hold it.
  defp add_mix_exs(project) do
    File.write!(Path.join(project, "mix.exs"), """
    defmodule Rf.MixProject do
      use Mix.Project
      def project, do: [app: :rf_fixture, version: "0.1.0"]
    end
    """)
  end

  defp new_tasks(before) do
    Giulia.TaskSupervisor
    |> Task.Supervisor.children()
    |> Enum.reject(&MapSet.member?(before, &1))
  end

  # Protects the roadmap goal: re-indexing an edited project does not take
  # it offline, and the result matches the files.
  test "a non-forced scan of an indexed project refreshes it", %{project: project} do
    index(project)
    generation = Generation.current(project)

    File.write!(Path.join(project, "lib/a.ex"), "defmodule Rf.A2 do\nend\n")
    File.rm!(Path.join(project, "lib/b.ex"))
    File.write!(Path.join(project, "lib/c.ex"), "defmodule Rf.C do\nend\n")

    assert :refreshing = Indexer.request_scan(project)
    assert %{status: :idle, refreshing: %{started_at: _}} = Indexer.status(project)
    wait_until(fn -> refresh_done?(project) end)

    assert modules(project) == ["Rf.A2", "Rf.C"]

    assert %{
             status: :idle,
             file_count: 2,
             last_refresh: %{status: "ok", reindexed: 2, removed: 1}
           } =
             Indexer.status(project)

    assert Generation.current(project) == generation + 2
    Freshness.invalidate(project)
    assert %{stale: 0, refreshing: false} = Freshness.report(project)
  end

  test "a refresh with nothing to re-index changes nothing", %{project: project} do
    index(project)
    generation = Generation.current(project)

    assert :refreshing = Indexer.request_scan(project)
    wait_until(fn -> refresh_done?(project) end)

    assert %{last_refresh: %{status: "unchanged"}} = Indexer.status(project)
    assert Generation.current(project) == generation
  end

  # Protects: while a refresh prepares its result, the project answers from
  # its previous index, other scan requests are ignored, and responses say
  # a refresh is running.
  @tag timeout: 120_000
  test "the current index answers while a refresh prepares", %{project: project} do
    add_mix_exs(project)
    index(project)
    File.write!(Path.join(project, "lib/a.ex"), "defmodule Rf.A2 do\nend\n")

    lock = Indexer.compile_lock_path(project)
    File.mkdir_p!(lock)
    assert :refreshing = Indexer.request_scan(project)

    assert modules(project) == ["Rf.A", "Rf.B", "Rf.MixProject"]
    assert :in_progress = Indexer.request_scan(project, force: true)
    assert rem(Generation.current(project), 2) == 0

    conn =
      :get
      |> conn("/api/index/modules?path=#{project}")
      |> Giulia.Daemon.Endpoint.call(Giulia.Daemon.Endpoint.init([]))

    assert conn.status == 200
    assert Plug.Conn.get_resp_header(conn, "x-giulia-index-refreshing") == ["true"]
    assert Plug.Conn.get_resp_header(conn, "x-giulia-index-stale") == ["1"]

    File.rmdir!(lock)
    wait_until(fn -> refresh_done?(project) end, 1_500)
    assert modules(project) == ["Rf.A2", "Rf.B", "Rf.MixProject"]
  end

  @tag timeout: 120_000
  test "a refresh that fails before writing leaves the index intact", %{project: project} do
    add_mix_exs(project)
    index(project)
    generation = Generation.current(project)
    File.write!(Path.join(project, "lib/a.ex"), "defmodule Rf.A2 do\nend\n")

    lock = Indexer.compile_lock_path(project)
    File.mkdir_p!(lock)
    before = MapSet.new(Task.Supervisor.children(Giulia.TaskSupervisor))
    assert :refreshing = Indexer.request_scan(project)
    Process.sleep(300)

    Enum.each(new_tasks(before), &Process.exit(&1, :kill))
    wait_until(fn -> refresh_done?(project) end)
    File.rmdir!(lock)

    assert %{status: :idle, last_refresh: %{status: "failed"}} = Indexer.status(project)
    assert modules(project) == ["Rf.A", "Rf.B", "Rf.MixProject"]
    assert Generation.current(project) == generation
  end

  # Protects R10: a refresh that dies half-way through writing never
  # leaves a half-written index answering; a forced scan rebuilds it, and
  # the generation stays odd until it is done.
  test "a refresh that dies while writing leads to a forced scan", ctx do
    index(ctx.project)
    File.write!(Path.join(ctx.project, "lib/a.ex"), "defmodule Rf.A2 do\nend\n")

    :sys.suspend(ctx.knowledge)
    before = MapSet.new(Task.Supervisor.children(Giulia.TaskSupervisor))
    assert :refreshing = Indexer.request_scan(ctx.project)
    wait_until(fn -> rem(Generation.current(ctx.project), 2) == 1 end)

    Enum.each(new_tasks(before), &Process.exit(&1, :kill))
    wait_until(fn -> Indexer.status(ctx.project).status in [:scanning, :building] end)
    assert rem(Generation.current(ctx.project), 2) == 1

    :sys.resume(ctx.knowledge)
    wait_until(fn -> Indexer.status(ctx.project).status == :idle end)

    assert modules(ctx.project) == ["Rf.A2", "Rf.B"]
    assert rem(Generation.current(ctx.project), 2) == 0
  end

  # Protects R6 end to end: a request that runs while a refresh writes is
  # held back and answers from the new index, never from a mix.
  test "a request during the write answers from the new index", ctx do
    index(ctx.project)
    File.write!(Path.join(ctx.project, "lib/a.ex"), "defmodule Rf.A2 do\nend\n")

    :sys.suspend(ctx.knowledge)
    assert :refreshing = Indexer.request_scan(ctx.project)
    wait_until(fn -> rem(Generation.current(ctx.project), 2) == 1 end)

    spawn(fn ->
      Process.sleep(300)
      :sys.resume(ctx.knowledge)
    end)

    conn =
      :get
      |> conn("/api/index/modules?path=#{ctx.project}")
      |> Giulia.Daemon.Endpoint.call(Giulia.Daemon.Endpoint.init([]))

    assert conn.status == 200
    names = conn.resp_body |> Jason.decode!() |> Map.fetch!("modules") |> Enum.map(& &1["name"])
    assert "Rf.A2" in names
    refute "Rf.A" in names
  end

  test "the scan endpoint and tool say whether they scan or refresh", %{project: project} do
    index(project)

    body = fn force ->
      conn =
        :post
        |> conn("/api/index/scan", Jason.encode!(%{path: project, force: force}))
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Giulia.Daemon.Endpoint.call(Giulia.Daemon.Endpoint.init([]))

      Jason.decode!(conn.resp_body)
    end

    assert %{"status" => "refreshing"} = body.(false)
    wait_until(fn -> refresh_done?(project) end)

    assert {:ok, %{status: "refreshing"}} = Giulia.MCP.Dispatch.Index.scan(%{"path" => project})
    wait_until(fn -> refresh_done?(project) end)

    assert %{"status" => "scanning"} = body.(true)
  end

  defp wait_until(fun, attempts \\ 500) do
    cond do
      fun.() -> :ok
      attempts > 0 -> Process.sleep(20) && wait_until(fun, attempts - 1)
      true -> flunk("condition never met")
    end
  end
end
