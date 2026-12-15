defmodule Giulia.Context.GenerationTest do
  @moduledoc """
  The index generation is odd exactly while a project's index is being
  changed (from the start of a scan to its final status, or during a
  single-file update) and even otherwise, whatever way the change ends.
  """
  use ExUnit.Case, async: false

  alias Giulia.Context.{Generation, Indexer}

  setup do
    project =
      Path.join(System.tmp_dir!(), "giulia_generation_#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(project, "lib"))
    # No mix.exs: the scan skips the compile step and stays quick.
    File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")
    File.write!(Path.join(project, "lib/a.ex"), "defmodule Gen.A do\nend\n")
    writer = Process.whereis(Giulia.Persistence.Writer)

    on_exit(fn ->
      :sys.resume(writer)
      wait_until(fn -> Indexer.status(project).status not in [:scanning, :building] end)
      File.rm_rf!(project)
    end)

    %{project: project, writer: writer}
  end

  # A forced scan clears the project's cache through the Writer: with the
  # Writer suspended, the scan is held while it changes the index.
  defp start_held_scan(project, writer) do
    :sys.suspend(writer)
    before = MapSet.new(Task.Supervisor.children(Giulia.TaskSupervisor))
    :ok = Indexer.scan(project, force: true)
    wait_until(fn -> Indexer.status(project).status in [:scanning, :building] end)

    Giulia.TaskSupervisor
    |> Task.Supervisor.children()
    |> Enum.reject(&MapSet.member?(before, &1))
  end

  test "a scan makes the generation odd until the project is idle", ctx do
    start = Generation.current(ctx.project)
    assert rem(start, 2) == 0

    start_held_scan(ctx.project, ctx.writer)
    assert Generation.current(ctx.project) == start + 1
    refute Generation.stable?(ctx.project, start + 1)

    :sys.resume(ctx.writer)
    wait_until(fn -> Indexer.status(ctx.project).status == :idle end)

    assert Generation.current(ctx.project) == start + 2
    assert Generation.stable?(ctx.project, start + 2)
  end

  # Protects: a scan that dies leaves the generation even, so readers of
  # the project are not held off for good.
  test "a scan that fails closes its change", ctx do
    start = Generation.current(ctx.project)
    tasks = start_held_scan(ctx.project, ctx.writer)

    Enum.each(tasks, &Process.exit(&1, :kill))
    wait_until(fn -> Indexer.status(ctx.project).status == :failed end)

    assert Generation.current(ctx.project) == start + 2
  end

  test "a single-file update is a change of its own", ctx do
    start = Generation.current(ctx.project)
    GenServer.cast(Indexer, {:scan_file, Path.join(ctx.project, "lib/a.ex"), ctx.project})

    wait_until(fn -> Generation.current(ctx.project) == start + 2 end)
    assert Generation.stable?(ctx.project, start + 2)
  end

  test "a generation never written is 0 and stable" do
    assert Generation.current("/never/indexed") == 0
    assert Generation.stable?("/never/indexed", 0)
    refute Generation.stable?("/never/indexed", 2)
  end

  defp wait_until(fun, attempts \\ 300) do
    cond do
      fun.() -> :ok
      attempts > 0 -> Process.sleep(20) && wait_until(fun, attempts - 1)
      true -> flunk("condition never met")
    end
  end
end
