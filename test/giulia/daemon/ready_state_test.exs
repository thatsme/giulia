defmodule Giulia.Daemon.ReadyStateTest do
  @moduledoc """
  Tests for `Helpers.ready_state/1` and the two gates built on it
  (`Helpers.require_scan_ready/2`, `Edge.resolve_ready/1`): a project this
  node has a cache for, but no index in memory, is rebuilt on the first
  request instead of being reported as never scanned.
  """
  use ExUnit.Case, async: false

  alias Giulia.Context.Indexer
  alias Giulia.Daemon.{Edge, Helpers}
  alias Giulia.Persistence.Store

  setup do
    project =
      Path.join(System.tmp_dir!(), "giulia_ready_state_#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(project, "lib"))
    # No mix.exs: the scan skips the compile step and stays quick.
    File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")
    File.write!(Path.join(project, "lib/a.ex"), "defmodule ReadyState.A do\nend\n")

    on_exit(fn ->
      wait_until(fn -> Indexer.status(project).status not in [:scanning, :building] end)
      forget(project)
      # The scan's AST writes are flushed in the background; closing the
      # CubDB under them crashes the flush.
      Giulia.Persistence.Writer.flush_now(project)
      Store.close(project)
      File.rm_rf!(project)
    end)

    %{project: project}
  end

  # Protects: a project whose cached graph was dropped at boot (daemon code
  # changed) is rebuilt on its first request. It used to stay "never
  # scanned" until someone posted a scan by hand.
  test "a cached project that is not in memory is scanned and reported pending",
       %{project: project} do
    create_cache!(project)
    assert %{status: :idle, file_count: 0} = Indexer.status(project)

    assert {:pending, reason} = Helpers.ready_state(project)
    assert reason =~ "rebuilding it from its cache"

    wait_until(fn -> Helpers.scan_state(project) == :ready end)
    assert Helpers.ready_state(project) == :ready
  end

  # Protects: a read request never starts a scan of a path this node has no
  # cache for (an unknown or mistyped path).
  test "a path with no cache stays not indexed and is not scanned", %{project: project} do
    refute Store.cached?(project)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:not_indexed, "project has never been scanned"} = Helpers.ready_state(project)
        Process.sleep(300)
      end)

    refute log =~ "Starting project scan: #{project}"
    assert %{status: :idle, file_count: 0} = Indexer.status(project)
  end

  # Protects: a failed scan is not retried on every request; the caller is
  # told to re-run it.
  test "a cached project whose last scan failed is not rescanned", %{project: project} do
    create_cache!(project)
    failed = %{status: :failed, last_scan: nil, file_count: 0, error: "boom"}

    :sys.replace_state(Indexer, fn state ->
      %{state | projects: Map.put(state.projects, project, failed)}
    end)

    assert {:not_indexed, reason} = Helpers.ready_state(project)
    assert reason =~ "last scan failed"
    assert %{status: :failed} = Indexer.status(project)
  end

  test "a missing or empty path is not indexed" do
    assert {:not_indexed, "missing :path param"} = Helpers.ready_state(nil)
    assert {:not_indexed, "empty :path param"} = Helpers.ready_state("")
  end

  # Protects: both protocol gates go through the rebuild, so REST and MCP
  # callers alike get "scan in progress" instead of "not indexed".
  test "the REST and MCP gates report the rebuild as a scan in progress",
       %{project: project} do
    create_cache!(project)

    assert {:not_ready, %{state: :scan_in_progress}} = Edge.resolve_ready(%{"path" => project})

    forget_when_done(project)

    conn = Plug.Test.conn(:get, "/")
    assert {:halt, conn} = Helpers.require_scan_ready(conn, project)
    assert conn.status == 409
    assert %{"state" => "scan_in_progress"} = Jason.decode!(conn.resp_body)
  end

  defp create_cache!(project) do
    {:ok, _db} = Store.get_db(project)
    Store.close(project)
    assert Store.cached?(project)
  end

  # Lets the scan started by one gate finish, then drops the project from
  # the Indexer so the next gate sees it out of memory again.
  defp forget_when_done(project) do
    wait_until(fn -> Indexer.status(project).status not in [:scanning, :building] end)
    forget(project)
  end

  defp forget(project) do
    :sys.replace_state(Indexer, fn state ->
      %{state | projects: Map.delete(state.projects, project)}
    end)
  end

  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() ->
        :ok

      attempts > 0 ->
        Process.sleep(100)
        wait_until(fun, attempts - 1)

      true ->
        flunk("condition not met within 10 s")
    end
  end
end
