defmodule Giulia.Context.FreshnessTest do
  @moduledoc """
  How far a project's index is behind its files on disk: changed (by
  content, not by modification time), added and deleted files; the cached
  report, its invalidation by a completed scan; and the two surfaces that
  carry it, the REST `x-giulia-index-stale` header and the MCP `_meta`.
  """
  use ExUnit.Case, async: false

  import Plug.Test

  alias Giulia.Context.{Freshness, Indexer}

  setup do
    project =
      Path.join(System.tmp_dir!(), "giulia_freshness_#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(project, "lib"))
    # No mix.exs: the scan skips the compile step and stays quick.
    File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")
    File.write!(Path.join(project, "lib/a.ex"), "defmodule Fresh.A do\nend\n")
    File.write!(Path.join(project, "lib/b.ex"), "defmodule Fresh.B do\nend\n")

    # The project's test cache is left open: closing it would race the
    # graph and metric writes that follow a scan.
    on_exit(fn ->
      wait_until(fn -> Indexer.status(project).status not in [:scanning, :building] end)
      File.rm_rf!(project)
    end)

    %{project: project, a: Path.join(project, "lib/a.ex"), b: Path.join(project, "lib/b.ex")}
  end

  # What the scan records for a file: modification time, hash, read time.
  defp recorded(paths, read_at \\ System.os_time(:second)) do
    table =
      Map.new(paths, fn path ->
        {:ok, %{mtime: mtime}} = File.stat(path)
        {path, {mtime, :crypto.hash(:sha256, File.read!(path)), read_at}}
      end)

    fn path -> Map.get(table, path, {nil, nil, nil}) end
  end

  defp set_mtime(path, mtime), do: File.touch!(path, mtime)

  defp later_mtime(path) do
    {:ok, %{mtime: {{y, mo, d}, {h, mi, s}}}} = File.stat(path)
    File.touch!(path, {{y + 1, mo, d}, {h, mi, s}})
  end

  describe "check/3" do
    test "an unchanged index is fresh", %{project: project, a: a, b: b} do
      assert %{stale: 0, sample: []} = Freshness.check(project, [a, b], recorded([a, b]))
    end

    # Protects: a file touched without being changed (checkout, copy) is
    # not reported; the content decides once the mtime differs.
    test "a touched but unchanged file is fresh", %{project: project, a: a, b: b} do
      stored = recorded([a, b])
      later_mtime(a)

      assert %{stale: 0} = Freshness.check(project, [a, b], stored)
    end

    test "an edited file is changed", %{project: project, a: a, b: b} do
      stored = recorded([a, b])
      File.write!(a, "defmodule Fresh.A do\n  def x, do: 1\nend\n")
      later_mtime(a)

      assert %{stale: 1, changed: 1, added: 0, deleted: 0, sample: ["lib/a.ex"]} =
               Freshness.check(project, [a, b], stored)
    end

    test "a new file is added and a removed one deleted", %{project: project, a: a, b: b} do
      stored = recorded([a, b])
      File.write!(Path.join(project, "lib/c.ex"), "defmodule Fresh.C do\nend\n")
      File.rm!(b)

      assert %{stale: 2, changed: 0, added: 1, deleted: 1} =
               Freshness.check(project, [a, b], stored)
    end

    # Protects: without a recorded hash a file whose mtime moved cannot be
    # shown unchanged; without a recorded mtime the hash still decides.
    test "missing records: no hash is changed, no mtime falls back to the hash",
         %{project: project, a: a, b: b} do
      later_mtime(a)

      [{^a, {_mtime, hash_a, _}}, {^b, {_m, hash_b, _}}] =
        Enum.map([a, b], &{&1, recorded([&1]).(&1)})

      stored = fn
        ^a -> {{{2000, 1, 1}, {0, 0, 0}}, nil, nil}
        ^b -> {nil, hash_b, nil}
      end

      assert %{changed: 1, sample: ["lib/a.ex"]} = Freshness.check(project, [a, b], stored)
      assert is_binary(hash_a)
    end

    test "an empty index reports every file as added", %{project: project} do
      assert %{stale: 2, added: 2} = Freshness.check(project, [], fn _ -> {nil, nil, nil} end)
    end

    # Protects: an edit in the same second as the read that produced the
    # fingerprint leaves the modification time as recorded (one-second
    # resolution); it must still be reported.
    test "an edit in the same second as the read is changed", %{project: project, a: a, b: b} do
      stored = recorded([a, b])
      {:ok, %{mtime: mtime}} = File.stat(a)

      File.write!(a, "defmodule Fresh.Z do\nend\n")
      set_mtime(a, mtime)

      assert %{changed: 1, sample: ["lib/a.ex"]} = Freshness.check(project, [a, b], stored)
    end

    test "a fingerprint without a read time is compared by content", %{
      project: project,
      a: a,
      b: b
    } do
      {:ok, %{mtime: mtime}} = File.stat(a)
      hash_b = :crypto.hash(:sha256, File.read!(b))
      {:ok, %{mtime: mtime_b}} = File.stat(b)

      stored = fn
        ^a -> {mtime, :crypto.hash(:sha256, "an older version"), nil}
        ^b -> {mtime_b, hash_b, nil}
      end

      assert %{changed: 1, sample: ["lib/a.ex"]} = Freshness.check(project, [a, b], stored)
    end

    # Protects the cost side of the rule: a file last modified well before
    # its read is trusted on its modification time and not read (a missing
    # hash would otherwise make it changed).
    test "a file modified well before its read is trusted on time", %{
      project: project,
      a: a,
      b: b
    } do
      old = {{2020, 1, 1}, {0, 0, 0}}
      set_mtime(a, old)
      set_mtime(b, old)

      stored = fn _path -> {old, nil, System.os_time(:second)} end

      assert %{stale: 0} = Freshness.check(project, [a, b], stored)
    end
  end

  describe "report/1" do
    test "nil for a missing, empty or never-indexed path", %{project: project} do
      assert Freshness.report(nil) == nil
      assert Freshness.report("") == nil
      assert Freshness.report(project) == nil
    end

    # Protects: the report is cached between scans, and a completed scan
    # drops it, so a rescan is reflected at once.
    test "cached until a scan of the project completes", %{project: project, a: a} do
      scan!(project)
      assert %{stale: 0} = Freshness.report(project)

      File.write!(a, "defmodule Fresh.A do\n  def y, do: 2\nend\n")
      later_mtime(a)
      assert %{stale: 0} = Freshness.report(project)

      Freshness.invalidate(project)
      assert %{stale: 1, changed: 1} = Freshness.report(project)

      scan!(project)
      assert %{stale: 0} = Freshness.report(project)
    end

    # Protects: requests that arrive while a project has no report wait for
    # one check, not one walk of the files each.
    test "concurrent requests without a report share one check", %{project: project} do
      scan!(project)
      Freshness.invalidate(project)

      checked =
        1..8
        |> Enum.map(fn _ -> Task.async(fn -> Freshness.report(project).checked_at end) end)
        |> Task.await_many(30_000)
        |> Enum.uniq()

      assert [%DateTime{}] = checked
    end

    # Protects: the poller's walk is stored as the report, so the next
    # request is answered from it instead of walking the files again.
    test "changes_with_report stores the report", %{project: project, a: a} do
      scan!(project)
      File.write!(a, "defmodule Fresh.A do\n  def w, do: 4\nend\n")
      later_mtime(a)
      Freshness.invalidate(project)

      assert %{changed: [^a], added: [], deleted: []} = Freshness.changes_with_report(project)

      File.write!(Path.join(project, "lib/c.ex"), "defmodule Fresh.C do\nend\n")
      assert %{stale: 1, changed: 1, added: 0} = Freshness.report(project)
    end

    # Protects: a request never waits for a check its project's cached
    # report can answer; an expired report is answered and replaced in the
    # background. Waits out the 15 s cache lifetime.
    @tag timeout: 60_000
    test "an expired report is answered at once and renewed in the background",
         %{project: project} do
      scan!(project)
      %{checked_at: first} = Freshness.report(project)

      File.write!(Path.join(project, "lib/c.ex"), "defmodule Fresh.C do\nend\n")
      Process.sleep(15_100)

      assert %{stale: 0, checked_at: ^first} = Freshness.report(project)

      assert :ok =
               wait_until(fn -> match?(%{stale: 1, added: 1}, Freshness.report(project)) end)
    end

    test "status_with_cache carries the report", %{project: project} do
      scan!(project)
      assert %{freshness: %{stale: 0}} = Indexer.status_with_cache(project)
    end
  end

  describe "surfaces" do
    test "REST: x-giulia-index-stale only when the index is behind", %{project: project, a: a} do
      scan!(project)
      fresh = get_status(project)
      assert Plug.Conn.get_resp_header(fresh, "x-giulia-index-stale") == []

      File.write!(Path.join(project, "lib/c.ex"), "defmodule Fresh.C do\nend\n")
      File.write!(a, "defmodule Fresh.A do\n  def z, do: 3\nend\n")
      later_mtime(a)
      Freshness.invalidate(project)

      stale = get_status(project)
      assert stale.status == 200
      assert Plug.Conn.get_resp_header(stale, "x-giulia-index-stale") == ["2"]
      assert %{"freshness" => %{"stale" => 2}} = Jason.decode!(stale.resp_body)
    end

    test "MCP: the report is in the tool result's _meta, content unchanged",
         %{project: project} do
      scan!(project)
      File.write!(Path.join(project, "lib/c.ex"), "defmodule Fresh.C do\nend\n")
      Freshness.invalidate(project)

      assert {:reply, response, _frame} =
               Giulia.MCP.Server.handle_tool_call(
                 "index_status",
                 %{"path" => project},
                 %Anubis.Server.Frame{}
               )

      assert %{"giulia/index_freshness" => %{stale: 1, added: 1}} = response.meta

      assert {:reply, unrelated, _} =
               Giulia.MCP.Server.handle_tool_call("index_status", %{}, %Anubis.Server.Frame{})

      refute Map.has_key?(unrelated.meta || %{}, "giulia/index_freshness")
    end
  end

  defp get_status(project) do
    conn(:get, "/api/index/status?path=#{project}")
    |> Giulia.Daemon.Endpoint.call(Giulia.Daemon.Endpoint.init([]))
  end

  defp scan!(project) do
    wait_until(fn -> Indexer.status(project).status not in [:scanning, :building] end)
    :ok = Indexer.scan(project, force: true)
    wait_until(fn -> match?(%{status: :scanning}, Indexer.status(project)) end, 20)

    wait_until(fn ->
      match?(%{status: :idle, file_count: n} when n > 0, Indexer.status(project))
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
        :timeout
    end
  end
end
