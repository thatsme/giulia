defmodule Giulia.Runtime.MonitorTest do
  @moduledoc """
  Tests for Runtime.Monitor's BOOT phase: it leaves BOOT only once its own
  project is ready.
  """
  use ExUnit.Case, async: false

  alias Giulia.Context.Indexer
  alias Giulia.Runtime.Monitor

  setup do
    project = Path.join(System.tmp_dir!(), "giulia_monitor_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(project, "lib"))
    # No mix.exs: the compile step is skipped, so the scan is quick.
    File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")
    File.write!(Path.join(project, "lib/a.ex"), "defmodule MonitorBoot.A do\nend\n")

    other = "/nonexistent/giulia_monitor_other_#{System.unique_integer([:positive])}"
    store = Process.whereis(Giulia.Knowledge.Store)
    previous_role = System.get_env("GIULIA_ROLE")

    on_exit(fn ->
      if Process.alive?(store), do: :sys.resume(store)
      restore_role(previous_role)
      File.rm_rf!(project)
    end)

    %{project: project, other: other, store: store, previous_role: previous_role}
  end

  # Protects: BOOT waits on the monitored project's own status. It used to
  # read the Indexer's last-active project, so any other project reported
  # :idle let the Monitor leave BOOT while its own project was still building.
  test "BOOT ends only when the monitored project is ready, not another one",
       %{project: project, other: other, store: store, previous_role: previous_role} do
    # While suspended, the Store cannot publish the graph, so the
    # monitored project stays :building.
    :sys.suspend(store)

    System.put_env("GIULIA_ROLE", "monitor")
    {:ok, pid} = Monitor.start_link(source_path: project)
    # The role is read only in init; restore it at once for other tests.
    restore_role(previous_role)

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    wait_until(fn -> Indexer.status(project).status == :building end)

    # Another project becomes the Indexer's last-active one, reported :idle.
    Indexer.register_warm_restored(other, 1)
    wait_until(fn -> Indexer.status().project_path == other end)
    assert %{status: :idle} = Indexer.status()

    # Several BOOT polls (every 500 ms) see the monitored project :building.
    Process.sleep(1_200)
    assert %{phase: :boot} = Monitor.status()

    :sys.resume(store)
    wait_until(fn -> Monitor.status().phase != :boot end)
    assert %{status: :idle} = Indexer.status(project)
    assert %{phase: :connect} = Monitor.status()
  end

  # Protects: BOOT also ends when the monitored project's scan ends
  # :empty (or :failed). It used to wait for :idle only, so the Monitor
  # polled forever and never connected to the worker.
  test "BOOT ends with a warning when the monitored project is empty",
       %{previous_role: previous_role} do
    empty =
      Path.join(System.tmp_dir!(), "giulia_monitor_empty_#{System.unique_integer([:positive])}")

    File.mkdir_p!(empty)
    File.write!(Path.join(empty, "GIULIA.md"), "# fixture\n")
    on_exit(fn -> File.rm_rf!(empty) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        System.put_env("GIULIA_ROLE", "monitor")
        {:ok, pid} = Monitor.start_link(source_path: empty)
        restore_role(previous_role)
        on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

        wait_until(fn -> Monitor.status().phase != :boot end)
      end)

    assert %{status: :empty} = Indexer.status(empty)
    assert %{phase: :connect} = Monitor.status()
    assert log =~ "ended empty"
  end

  # Protects the count shown beside the listed profiles: it used to be the
  # profiles recorded since this boot, 0 after a restart while the saved
  # ones were still listed.
  test "the status counts the profiles saved for its project", %{project: project, other: other} do
    {:ok, db} = Giulia.Persistence.Store.get_db(project)
    state = %{phase: :watch, source_path: project, burst_start: nil}

    assert {:reply, %{profiles_count: 0}, ^state} = Monitor.handle_call(:status, self(), state)

    CubDB.put(db, {:profile, project, "2026-12-17T08:00:00Z"}, %{})
    CubDB.put(db, {:profile, project, "2026-12-17T08:05:00Z"}, %{})
    CubDB.put(db, {:profile, other, "2026-12-17T08:10:00Z"}, %{})

    assert {:reply, %{profiles_count: 2, burst_active: false}, _} =
             Monitor.handle_call(:status, self(), state)
  end

  defp restore_role(nil), do: System.delete_env("GIULIA_ROLE")
  defp restore_role(role), do: System.put_env("GIULIA_ROLE", role)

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
