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

  # What the scan records for a file: its modification time and hash.
  defp recorded(paths) do
    table =
      Map.new(paths, fn path ->
        {:ok, %{mtime: mtime}} = File.stat(path)
        {path, {mtime, :crypto.hash(:sha256, File.read!(path))}}
      end)

    fn path -> Map.get(table, path, {nil, nil}) end
  end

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
      [{^a, {_mtime, hash_a}}, {^b, {_m, hash_b}}] = Enum.map([a, b], &{&1, recorded([&1]).(&1)})

      stored = fn
        ^a -> {{{2000, 1, 1}, {0, 0, 0}}, nil}
        ^b -> {nil, hash_b}
      end

      assert %{changed: 1, sample: ["lib/a.ex"]} = Freshness.check(project, [a, b], stored)
      assert is_binary(hash_a)
    end

    test "an empty index reports every file as added", %{project: project} do
      assert %{stale: 2, added: 2} = Freshness.check(project, [], fn _ -> {nil, nil} end)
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
