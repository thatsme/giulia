defmodule Giulia.Knowledge.TestBlockEdgesTest do
  @moduledoc """
  A function that only tests call has a caller in the graph, and counting the
  tests changes nothing for what is computed from functions and modules.
  """
  use ExUnit.Case, async: true

  alias Giulia.Knowledge.Builder
  alias Giulia.Knowledge.Topology

  @lib """
  defmodule Shop.Cart do
    def add(item), do: item
    def total(items), do: items
    def clear, do: :ok
    def unused, do: :ok
  end
  """

  defp graph(test_source) do
    dir = Path.join(System.tmp_dir!(), "giulia_blocks_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    for {name, source} <- [{"cart.ex", @lib}, {"cart_test.exs", test_source}], into: %{} do
      path = Path.join(dir, name)
      File.write!(path, source)
      {:ok, data} = Giulia.AST.Processor.analyze_file(path)
      {path, data}
    end
    |> Builder.build_graph()
  end

  defp function_edges(graph, module) do
    {:ok, impact} = Topology.impact_map(graph, module, 1)
    Map.new(impact.function_edges, fn {name, targets} -> {name, Enum.sort(targets)} end)
  end

  test "calls, captures and local calls of each block have its ExUnit name" do
    graph =
      graph("""
      defmodule Shop.CartTest do
        use ExUnit.Case
        alias Shop.Cart

        setup do
          Cart.clear()
        end

        test "v1.2 adds a/b" do
          assert Cart.add(1) == 1
        end

        describe "many" do
          test "in order" do
            Enum.map([1], &Cart.add/1) |> helper()
          end
        end

        for n <- [1, 2] do
          test "number \#{n}", do: Cart.total([])
        end

        defp helper(x), do: x
      end
      """)

    assert function_edges(graph, "Shop.CartTest") == %{
             "setup at line 5/1" => ["Shop.Cart.clear/0"],
             "test v1.2 adds a/b/1" => ["Shop.Cart.add/1"],
             "test many in order/1" => ["Shop.Cart.add/1", "Shop.CartTest.helper/1"],
             "test at line 20/1" => ["Shop.Cart.total/1"]
           }

    assert Graph.in_neighbors(graph, "Shop.Cart.unused/0") == []
  end

  # An alias holds in its own block only, and a module defined in a test is not
  # the test.
  test "a block has its own aliases, and not the code of modules inside it" do
    graph =
      graph("""
      defmodule Shop.CartTest do
        use ExUnit.Case

        test "aliased" do
          alias Shop.Cart, as: C
          C.add(1)
        end

        test "not aliased", do: C.total([])

        test "a module" do
          defmodule Fake do
            def run, do: Shop.Cart.clear()
          end

          Shop.Cart.add(2)
        end
      end
      """)

    assert function_edges(graph, "Shop.CartTest") == %{
             "test aliased/1" => ["Shop.Cart.add/1"],
             "test a module/1" => ["Shop.Cart.add/1"]
           }
  end

  test "blocks are no functions, belong to their own module and add no module edge" do
    source = fn body ->
      """
      defmodule Shop.CartTest do
        use ExUnit.Case
        #{body}

        defmodule Deep do
          use ExUnit.Case
          test "deep", do: Shop.Cart.add(1)
        end
      end
      """
    end

    without = graph(source.(""))
    with_test = graph(source.(~s|test "x. y", do: Shop.Cart.clear()|))

    assert function_edges(with_test, "Shop.CartTest") == %{"test x. y/1" => ["Shop.Cart.clear/0"]}

    assert function_edges(with_test, "Shop.CartTest.Deep") == %{
             "test deep/1" => ["Shop.Cart.add/1"]
           }

    assert Topology.stats(with_test).type_counts == Topology.stats(without).type_counts
    assert module_edges(with_test) == module_edges(without)
  end

  defp module_edges(graph) do
    module? = &(:module in Graph.vertex_labels(graph, &1))
    for e <- Graph.edges(graph), module?.(e.v1), module?.(e.v2), do: {e.v1, e.v2, e.label}
  end

  # A function that only tests call was "low risk, 0 callers" with no word about them.
  test "pre_impact_check lists the tests that call the function, outside the risk" do
    graph =
      graph("""
      defmodule Shop.CartTest do
        use ExUnit.Case
        test "v1.2 adds a/b", do: Shop.Cart.add(1)
        setup do: Shop.Cart.add(2)
      end
      """)

    check = fn target ->
      {:ok, result} =
        Giulia.Knowledge.Insights.pre_impact_check(graph, "/no/project", %{
          "action" => "remove_function",
          "module" => "Shop.Cart",
          "target" => target
        })

      result
    end

    result = check.("add/1")
    assert result.test_caller_count == 2

    assert Enum.map(result.test_callers, &{&1.module, &1.test}) == [
             {"Shop.CartTest", "setup at line 4"},
             {"Shop.CartTest", "test v1.2 adds a/b"}
           ]

    assert result.warnings == ["TESTS: 2 test blocks in 1 modules call Shop.Cart.add/1"]

    assert List.last(result.phases) ==
             %{phase: 2, description: "Update tests", modules: ["Shop.CartTest"]}

    assert {result.affected_count, result.risk_score} == {0, 0}

    unused = check.("unused/0")
    assert {unused.test_callers, unused.warnings, length(unused.phases)} == {[], [], 1}
  end

  test "a file with no blocks, or with an empty one, adds no vertex" do
    graph =
      graph("""
      defmodule Shop.CartTest do
        use ExUnit.Case
        setup :named
        test "not written yet"
        test "empty", do: nil
        def named(_), do: :ok
      end
      """)

    assert Enum.filter(Graph.vertices(graph), &(:test in Graph.vertex_labels(graph, &1))) == []
  end
end
