defmodule Giulia.Core.ProjectContext.StartIndexingTest do
  @moduledoc """
  A project context, started on the first request that needs one (the
  architect brief's constitution, `/api/ping`, ...), scans its project only
  when the project is not already indexed and ready.
  """
  use ExUnit.Case, async: false

  alias Giulia.Context.Indexer
  alias Giulia.Core.ContextManager

  setup do
    project =
      Path.join(System.tmp_dir!(), "giulia_ctx_indexing_#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(project, "lib"))
    File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")
    File.write!(Path.join(project, "lib/a.ex"), "defmodule CtxIndexing.A do\nend\n")

    on_exit(fn ->
      ContextManager.shutdown_project(project)
      wait_until(fn -> Indexer.status(project).status not in [:scanning, :building] end)
      File.rm_rf!(project)
    end)

    %{project: project}
  end

  # Protects: the first brief/ping for an indexed project used to start a
  # full scan, recompiling it and holding it in 409 for up to a minute.
  test "an indexed, ready project is not rescanned when its context starts",
       %{project: project} do
    :ok = Indexer.scan(project, force: true)

    wait_until(fn ->
      match?(%{status: :idle, file_count: n} when n > 0, Indexer.status(project))
    end)

    %{last_scan: last_scan} = Indexer.status(project)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:ok, _pid} = ContextManager.get_context(project)
        Process.sleep(500)
      end)

    assert log =~ "already indexed — no scan on context start"
    refute log =~ "Starting project scan: #{project}"
    assert %{status: :idle, last_scan: ^last_scan} = Indexer.status(project)
  end

  test "a project that is not indexed is scanned when its context starts", %{project: project} do
    assert %{status: :idle, file_count: 0} = Indexer.status(project)

    assert {:ok, _pid} = ContextManager.get_context(project)

    wait_until(fn ->
      match?(%{status: :idle, file_count: n} when n > 0, Indexer.status(project))
    end)

    assert %{file_count: 1} = Indexer.status(project)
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
