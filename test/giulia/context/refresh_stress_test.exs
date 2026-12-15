defmodule Giulia.Context.RefreshStressTest do
  @moduledoc """
  Edits, refreshes and requests running at the same time: an editor
  rewrites, adds and deletes files at random while refreshes are requested
  over and over and requests read the index. No request fails, and once the
  editor stops and a last refresh completes, the index holds exactly the
  modules the files define and reports nothing behind.
  """
  use ExUnit.Case, async: false

  import Plug.Test

  alias Giulia.Context.{Freshness, Generation, Indexer, Store}

  @files 20
  @edit_ms 4_000

  setup do
    project =
      Path.join(System.tmp_dir!(), "giulia_stress_#{System.unique_integer([:positive])}")

    File.mkdir_p!(Path.join(project, "lib"))
    File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")
    for n <- 1..@files, do: write(project, n, 0)

    on_exit(fn ->
      wait_until(fn ->
        status = Indexer.status(project)
        status.status not in [:scanning, :building] and status[:refreshing] == nil
      end)

      File.rm_rf!(project)
    end)

    %{project: project}
  end

  defp path(project, n), do: Path.join(project, "lib/m#{n}.ex")

  # Atomic replace, as most editors save.
  defp write(project, n, version) do
    tmp = path(project, n) <> ".tmp"
    File.write!(tmp, "defmodule St.M#{n}.V#{version} do\nend\n")
    File.rename!(tmp, path(project, n))
  end

  defp editor(project, deadline) do
    if System.monotonic_time(:millisecond) < deadline do
      n = :rand.uniform(@files + 5)

      case :rand.uniform(3) do
        1 -> File.rm(path(project, n))
        _ -> write(project, n, :rand.uniform(1000))
      end

      Process.sleep(:rand.uniform(15))
      editor(project, deadline)
    end
  end

  defp expected_modules(project) do
    project
    |> Path.join("lib/*.ex")
    |> Path.wildcard()
    |> Enum.map(fn file ->
      [_, name] = Regex.run(~r/defmodule (\S+) do/, File.read!(file))
      name
    end)
    |> Enum.sort()
  end

  defp indexed_modules(project) do
    project
    |> Store.all_asts()
    |> Enum.flat_map(fn {_file, ast} -> Enum.map(ast.modules, & &1.name) end)
    |> Enum.sort()
  end

  @tag timeout: 180_000
  test "edits, refreshes and requests together leave an index equal to the files", %{
    project: project
  } do
    assert :scanning = Indexer.request_scan(project, force: true)

    wait_until(fn ->
      match?(%{status: :idle, file_count: n} when n > 0, Indexer.status(project))
    end)

    deadline = System.monotonic_time(:millisecond) + @edit_ms
    editing = Task.async(fn -> editor(project, deadline) end)

    refreshing =
      Task.async(fn ->
        Stream.repeatedly(fn ->
          Indexer.request_scan(project)
          Process.sleep(50)
        end)
        |> Enum.take_while(fn _ -> System.monotonic_time(:millisecond) < deadline end)
      end)

    statuses =
      Stream.repeatedly(fn ->
        conn =
          :get
          |> conn("/api/index/modules?path=#{project}")
          |> Giulia.Daemon.Endpoint.call(Giulia.Daemon.Endpoint.init([]))

        conn.status
      end)
      |> Stream.take_while(fn _ -> System.monotonic_time(:millisecond) < deadline end)
      |> Enum.to_list()

    Task.await(editing, 30_000)
    Task.await(refreshing, 30_000)

    # Requests either answered or asked to retry; none failed. And the
    # project was available while it was edited and re-indexed: a re-index
    # that took it offline (409) would fail this.
    frequencies = Enum.frequencies(statuses)
    assert statuses != []
    assert Enum.all?(statuses, &(&1 in [200, 409])), inspect(frequencies)
    assert Map.get(frequencies, 200, 0) >= 0.95 * length(statuses), inspect(frequencies)

    # Settle: the last refresh picks up whatever the editor left.
    wait_until(fn -> Indexer.status(project)[:refreshing] == nil end)
    Indexer.request_scan(project)
    wait_until(fn -> Indexer.status(project)[:refreshing] == nil end)

    assert indexed_modules(project) == expected_modules(project)
    assert rem(Generation.current(project), 2) == 0
    Freshness.invalidate(project)
    assert %{stale: 0} = Freshness.report(project)
  end

  defp wait_until(fun, attempts \\ 1_500) do
    cond do
      fun.() -> :ok
      attempts > 0 -> Process.sleep(20) && wait_until(fun, attempts - 1)
      true -> flunk("condition never met")
    end
  end
end
