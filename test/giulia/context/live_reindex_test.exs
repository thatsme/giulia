defmodule Giulia.Context.LiveReindexTest do
  @moduledoc """
  The poller refreshes an active project once its changed files have
  stopped changing: not while they keep changing, not for a project nobody
  is using, and not twice for the same unchanged files.
  """
  use ExUnit.Case, async: false

  alias Giulia.Context.{Indexer, LiveReindex, Store}

  @table :giulia_live_reindex_activity_test

  describe "step/4" do
    @sig [{"/p/lib/a.ex", {1, 10}}]
    @other [{"/p/lib/a.ex", {2, 11}}]

    test "nothing behind the index, or nothing new since the last refresh, clears" do
      assert {:clear, nil} = LiveReindex.step([], {@sig, 1}, nil, 2)
      assert {:clear, nil} = LiveReindex.step(@sig, nil, @sig, 2)
    end

    # Protects the quiet period: files still changing never start a refresh.
    test "a refresh starts only after quiet_polls identical polls" do
      assert {:wait, {@sig, 1}} = LiveReindex.step(@sig, nil, nil, 2)
      assert {:refresh, nil} = LiveReindex.step(@sig, {@sig, 1}, nil, 2)
      assert {:wait, {@other, 1}} = LiveReindex.step(@other, {@sig, 1}, nil, 2)
      assert {:wait, {@sig, 2}} = LiveReindex.step(@sig, {@sig, 1}, nil, 3)
    end

    test "a file changed again after its refresh starts a new quiet period" do
      assert {:wait, {@other, 1}} = LiveReindex.step(@other, nil, @sig, 2)
    end

    test "quiet_polls of 1 refreshes at the first sighting" do
      assert {:refresh, nil} = LiveReindex.step(@sig, nil, nil, 1)
    end
  end

  describe "touch/2" do
    test "is a no-op for a missing path or before the poller has a table" do
      assert :ok = LiveReindex.touch(nil, @table)
      assert :ok = LiveReindex.touch("", @table)
      assert :ok = LiveReindex.touch("/p", :giulia_live_reindex_no_such_table)
    end
  end

  describe "polling" do
    setup do
      project =
        Path.join(System.tmp_dir!(), "giulia_live_#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(project, "lib"))
      File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")
      File.write!(Path.join(project, "lib/a.ex"), "defmodule Lr.A do\nend\n")

      assert :scanning = Indexer.request_scan(project, force: true)

      wait_until(fn ->
        match?(%{status: :idle, file_count: n} when n > 0, Indexer.status(project))
      end)

      on_exit(fn ->
        wait_until(fn ->
          status = Indexer.status(project)
          status.status not in [:scanning, :building] and status[:refreshing] == nil
        end)

        File.rm_rf!(project)
      end)

      %{project: project}
    end

    defp start_poller(opts \\ []) do
      defaults = [
        name: :giulia_live_reindex_test,
        table: @table,
        enabled: true,
        poll_ms: 100,
        quiet_polls: 2,
        active_ms: 60_000
      ]

      start_supervised!({LiveReindex, Keyword.merge(defaults, opts)})
    end

    defp modules(project) do
      project
      |> Store.all_asts()
      |> Enum.flat_map(fn {_file, ast} -> Enum.map(ast.modules, & &1.name) end)
    end

    defp edit(project, name),
      do: File.write!(Path.join(project, "lib/a.ex"), "defmodule #{name} do\nend\n")

    # Protects the roadmap goal: an edit reaches the index without a manual scan.
    test "an edit to an active project is refreshed once the files stop changing", %{
      project: project
    } do
      start_poller()
      LiveReindex.touch(project, @table)
      edit(project, "Lr.A2")

      wait_until(fn -> match?(%{last_refresh: %{status: "ok"}}, Indexer.status(project)) end)
      assert modules(project) == ["Lr.A2"]
    end

    test "files that keep changing are not refreshed until they stop", %{project: project} do
      start_poller()
      LiveReindex.touch(project, @table)

      deadline = System.monotonic_time(:millisecond) + 1_200

      Stream.iterate(1, &(&1 + 1))
      |> Enum.take_while(fn n ->
        # Size changes with n, so the signature changes at every poll.
        edit(project, "Lr.A#{String.duplicate("x", n)}")
        Process.sleep(40)
        System.monotonic_time(:millisecond) < deadline
      end)

      refute Map.has_key?(Indexer.status(project), :last_refresh)
      wait_until(fn -> match?(%{last_refresh: %{status: "ok"}}, Indexer.status(project)) end)
    end

    # Protects: a file that fails to parse stays behind the index; it is
    # refreshed once, not again at every quiet period, until it changes.
    test "files that did not change since their refresh are not refreshed again", %{
      project: project
    } do
      start_poller()
      LiveReindex.touch(project, @table)
      File.write!(Path.join(project, "lib/a.ex"), "defmodule Lr.A do\n  def (\n")

      wait_until(fn -> Map.has_key?(Indexer.status(project), :last_refresh) end)
      %{last_refresh: %{at: first}} = Indexer.status(project)
      Process.sleep(800)

      assert %{last_refresh: %{at: ^first}} = Indexer.status(project)

      edit(project, "Lr.A3")
      wait_until(fn -> modules(project) == ["Lr.A3"] end)
    end

    test "a project nobody requested is not polled", %{project: project} do
      start_poller()
      edit(project, "Lr.A2")
      Process.sleep(800)

      assert modules(project) == ["Lr.A"]
      refute Map.has_key?(Indexer.status(project), :last_refresh)
    end

    # Protects: an edit of live_reindex.json from the monitor interface takes
    # effect without a restart.
    test "reload/1 reads the file in use again", %{project: _project} do
      dir =
        Path.join(System.tmp_dir!(), "giulia_lr_overrides_#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      previous = System.get_env("GIULIA_CONFIG_DIR")
      System.put_env("GIULIA_CONFIG_DIR", dir)

      on_exit(fn ->
        if previous,
          do: System.put_env("GIULIA_CONFIG_DIR", previous),
          else: System.delete_env("GIULIA_CONFIG_DIR")

        File.rm_rf!(dir)
      end)

      start_supervised!(
        {LiveReindex,
         name: :giulia_live_reindex_test, table: @table, enabled: true, quiet_polls: 2}
      )

      file = Giulia.Config.Files.default_path("live_reindex.json")
      local = file |> File.read!() |> Jason.decode!() |> Map.put("poll_seconds", 7)
      File.write!(Path.join(dir, "live_reindex.json"), Jason.encode!(local))

      assert {:ok, %{poll_ms: 7_000, enabled: true}} =
               LiveReindex.reload(:giulia_live_reindex_test)

      File.rm!(Path.join(dir, "live_reindex.json"))
      assert {:ok, %{poll_ms: 5_000}} = LiveReindex.reload(:giulia_live_reindex_test)
    end

    test "a disabled poller does nothing", %{project: project} do
      start_poller(enabled: false)
      LiveReindex.touch(project, @table)
      edit(project, "Lr.A2")
      Process.sleep(800)

      assert modules(project) == ["Lr.A"]
    end
  end

  test "an invalid setting is refused at start" do
    Process.flag(:trap_exit, true)

    assert {:error, {%RuntimeError{message: message}, _}} =
             LiveReindex.start_link(name: :giulia_live_reindex_bad, table: @table, poll_ms: 0)

    assert message =~ "poll_ms must be a positive integer"
  end

  defp wait_until(fun, attempts \\ 500) do
    cond do
      fun.() -> :ok
      attempts > 0 -> Process.sleep(20) && wait_until(fun, attempts - 1)
      true -> flunk("condition never met")
    end
  end
end
