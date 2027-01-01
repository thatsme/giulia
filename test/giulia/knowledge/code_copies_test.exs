defmodule Giulia.Knowledge.CodeCopiesTest do
  @moduledoc """
  The groups `/api/knowledge/code_copies` lists: which are shown, in what
  order, where their members are, and that they follow the index.
  """
  use ExUnit.Case, async: false

  import Plug.Test

  alias Giulia.AST.Processor
  alias Giulia.Config.Relevance
  alias Giulia.Context.{Indexer, Store}
  alias Giulia.Daemon.Endpoint
  alias Giulia.Knowledge.{Facade, TestFiles}
  alias Giulia.MCP.Dispatch

  @copied "x |> Enum.map(&(&1 * 2)) |> Enum.filter(&(&1 > 10)) |> Enum.reduce(0, &+/2)"

  setup do
    project = Path.join(System.tmp_dir!(), "giulia_copies_#{System.unique_integer([:positive])}")
    on_exit(fn -> Store.clear_asts(project) end)
    %{project: project}
  end

  defp put(project, file, source) do
    path = Path.join(project, file)
    {:ok, info} = Processor.analyze_source(source, path)
    :ets.insert(Store, {{:ast, project, path}, info})
    info
  end

  defp source(module, name, body \\ @copied),
    do: "defmodule #{module} do\n  def #{name}(x), do: #{body}\nend\n"

  defp find(project, params \\ %{}), do: Facade.code_copies(project, params)

  test "a group has its members, their lines, its size and its copies", %{project: p} do
    put(p, "lib/a.ex", source("Shop.A", "one"))
    put(p, "lib/b.ex", source("Shop.B", "two"))
    put(p, "lib/c.ex", source("Shop.C", "three", "x |> Enum.sort() |> Enum.take(5)"))

    assert %{total: 1, count: 1, tests_only_left_out: 0, min_size: 15, groups: [group]} = find(p)
    assert %{copies: 2, where: "product", module_names: [], size: size} = group
    assert size >= 15

    assert group.members == [
             %{
               module: "Shop.A",
               function: "one",
               arity: 1,
               file: Path.join(p, "lib/a.ex"),
               line: 2,
               end_line: 2
             },
             %{
               module: "Shop.B",
               function: "two",
               arity: 1,
               file: Path.join(p, "lib/b.ex"),
               line: 2,
               end_line: 2
             }
           ]
  end

  test "groups go by copies times size, then by size", %{project: p} do
    big = "{#{@copied}, #{@copied}}"
    for n <- 1..2, do: put(p, "lib/big#{n}.ex", source("Shop.Big#{n}", "f", big))
    for n <- 1..5, do: put(p, "lib/small#{n}.ex", source("Shop.Small#{n}", "f"))

    assert %{groups: [%{copies: 5}, %{copies: 2}], total: 2} = find(p)
    assert %{groups: [%{copies: 5}], total: 2, count: 1} = find(p, %{"max" => "1"})
  end

  test "a function at the minimum size is listed, one below is not", %{project: p} do
    %{functions: [%{body: %{size: size}}]} = put(p, "lib/a.ex", source("Shop.A", "one"))
    put(p, "lib/b.ex", source("Shop.B", "two"))

    assert %{total: 1} = find(p, %{"min_size" => "#{size}"})
    assert %{total: 0, groups: []} = find(p, %{"min_size" => "#{size + 1}"})
  end

  test "a minimum size or maximum that is not a number above 0 gives the default", %{project: p} do
    for bad <- [nil, "", "x", "0", "-1"] do
      assert find(p, %{"min_size" => bad, "max" => bad}).min_size == Relevance.copies_min_size()
    end
  end

  test "groups only in tests are left out and counted, unless all are asked for", %{project: p} do
    other = "x |> Enum.map(&(&1 * 3)) |> Enum.filter(&(&1 > 11)) |> Enum.reduce(1, &+/2)"
    third = "x |> Enum.map(&(&1 * 4)) |> Enum.filter(&(&1 > 12)) |> Enum.reduce(2, &+/2)"
    put(p, "test/a_test.exs", source("Shop.ATest", "f"))
    put(p, "test/support/b.ex", source("Shop.B", "f"))
    put(p, "lib/c.ex", source("Shop.C", "f", other))
    put(p, "test/c_test.exs", source("Shop.CTest", "f", other))
    put(p, "lib/d.ex", source("Shop.D", "f", third))
    put(p, "lib/e.ex", source("Shop.E", "f", third))

    assert %{total: 2, tests_only_left_out: 1, groups: shown} = find(p)
    assert shown |> Enum.map(& &1.where) |> Enum.sort() == ["both", "product"]

    assert %{total: 3, tests_only_left_out: 0, groups: all} = find(p, %{"all" => "true"})
    assert all |> Enum.map(& &1.where) |> Enum.sort() == ["both", "product", "tests"]
  end

  test "which files are tests" do
    for path <- ~w(test/a_test.exs test/support/b.ex apps/shop/test/c.ex lib/shop/cart_test.exs),
        do: assert(TestFiles.test_file?(path), path)

    for path <- ~w(lib/shop/test/a.ex lib/test.ex apps/shop/lib/test/c.ex test.ex mix.exs),
        do: refute(TestFiles.test_file?(path), path)
  end

  test "a multi-type defimpl is not a copy of itself", %{project: p} do
    put(p, "lib/a.ex", """
    defimpl Shop.Price, for: [Shop.A, Shop.B] do
      def of(x), do: #{@copied}
    end
    """)

    assert %{total: 0} = find(p)
  end

  test "a project without functions, and one not indexed", %{project: p} do
    assert %{total: 0, groups: []} = find(p)
    put(p, "lib/a.ex", "defmodule Shop.A do\nend\n")
    assert %{total: 0, groups: []} = find(p)
  end

  describe "on an indexed project" do
    setup %{project: project} do
      File.mkdir_p!(Path.join(project, "lib"))
      File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")
      File.write!(Path.join(project, "lib/a.ex"), source("Shop.A", "one"))
      File.write!(Path.join(project, "lib/b.ex"), "defmodule Shop.B do\nend\n")

      on_exit(fn ->
        wait_until(fn -> idle?(project) end)
        File.rm_rf!(project)
      end)

      :scanning = Indexer.request_scan(project, force: true)
      wait_until(fn -> match?(%{status: :idle, file_count: 2}, Indexer.status(project)) end)
      :ok
    end

    # Protects: an edit reaches the groups through the normal refresh.
    test "a copy appears and disappears with a refresh, over REST and MCP", %{project: p} do
      assert %{"total" => 0} = rest(p)

      File.write!(Path.join(p, "lib/b.ex"), source("Shop.B", "two"))
      refresh(p)
      assert %{"total" => 1, "groups" => [%{"copies" => 2}]} = answer = rest(p)

      assert {:ok, mcp} = Dispatch.Knowledge.code_copies(%{"path" => p})
      assert mcp |> Jason.encode!() |> Jason.decode!() == answer

      File.write!(Path.join(p, "lib/b.ex"), source("Shop.B", "two", "x"))
      refresh(p)
      assert %{"total" => 0} = rest(p)
    end

    # Protects: the fingerprints are in the cache a restart reads.
    test "the answer is the same from the cached index", %{project: p} do
      File.write!(Path.join(p, "lib/b.ex"), source("Shop.B", "two"))
      refresh(p)
      before = rest(p)
      assert before["total"] == 1

      Giulia.Persistence.Writer.flush_now(p)
      :ets.match_delete(Store, {{:ast, p, :_}, :_})
      assert %{"total" => 0} = rest(p)

      assert {:ok, []} = Giulia.Persistence.Loader.load_project(p)
      assert rest(p) == before
    end

    # Protects: a cache written before the fingerprints existed is not served:
    # the first request is refused and has the project scanned in full.
    test "after an update the project is scanned again, then answers", %{project: p} do
      File.write!(Path.join(p, "lib/b.ex"), source("Shop.B", "two"))
      refresh(p)
      before = rest(p)

      Giulia.Persistence.Writer.flush_now(p)
      {:ok, db} = Giulia.Persistence.Store.get_db(p)
      CubDB.put(db, {:meta, :schema_version}, 13)
      assert {:cold_start, _} = Giulia.Persistence.Loader.load_project(p)
      :ets.match_delete(Store, {{:ast, p, :_}, :_})
      :ok = Indexer.forget(p)

      refused = request("/api/knowledge/code_copies?path=#{p}")
      assert refused.status == 409
      assert refused.resp_body =~ "rebuilding it from its cache"

      wait_until(fn -> match?(%{status: :idle, file_count: 2}, Indexer.status(p)) end)
      assert rest(p) == before
    end
  end

  test "a project that is not indexed gets 409, a request without path 400" do
    assert request("/api/knowledge/code_copies?path=/projects/never_indexed").status == 409
    assert request("/api/knowledge/code_copies").status == 400
  end

  defp request(url), do: Endpoint.call(conn(:get, url), Endpoint.init([]))

  defp rest(project) do
    conn = request("/api/knowledge/code_copies?path=#{project}")
    assert conn.status == 200
    Jason.decode!(conn.resp_body)
  end

  defp refresh(project) do
    :refreshing = Indexer.request_scan(project)
    wait_until(fn -> idle?(project) end)
  end

  defp idle?(project) do
    status = Indexer.status(project)
    status.status not in [:scanning, :building] and status[:refreshing] == nil
  end

  defp wait_until(check, tries \\ 300) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("condition not reached")
      true -> Process.sleep(50) && wait_until(check, tries - 1)
    end
  end
end
