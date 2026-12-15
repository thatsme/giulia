defmodule Giulia.Knowledge.IsolatedComplexityTest do
  @moduledoc """
  `heatmap` with `risk_type=isolated_complexity` keeps the modules with high
  complexity and low fan-in; an unknown risk type is refused; without the
  parameter the heatmap is unchanged.
  """
  use ExUnit.Case, async: false

  alias Giulia.Knowledge.{Metrics, Store}

  @table :giulia_knowledge_graphs
  @config %{min_complexity: 30, max_fan_in: 1}

  defp module(name, complexity, fan_in) do
    %{
      module: name,
      file: "lib/#{name}.ex",
      score: 40,
      zone: "yellow",
      breakdown: %{complexity: complexity, centrality: fan_in, has_test: false, max_coupling: 0}
    }
  end

  # The heatmap's own complexity (file-level) is set high everywhere: the
  # filter must use the module's own complexity, given separately.
  defp own(entries), do: Map.new(entries)

  describe "isolated_complexity/4" do
    # Protects the thresholds, inclusive at both ends.
    test "keeps own complexity at or above the minimum and fan-in at or below the maximum" do
      modules = [
        module("AtBoth", 999, 1),
        module("Higher", 999, 0),
        module("TooSimple", 999, 0),
        module("TooUsed", 999, 2)
      ]

      complexity = own([{"AtBoth", 30}, {"Higher", 80}, {"TooSimple", 29}, {"TooUsed", 90}])

      assert [
               %{module: "Higher", complexity: 80, fan_in: 0, zone: "yellow", has_test: false},
               %{module: "AtBoth", complexity: 30, fan_in: 1}
             ] = Metrics.isolated_complexity(modules, complexity, @config, MapSet.new())
    end

    # Protects against the file-level heatmap complexity: a small module
    # defined next to a large one is not complex.
    test "a module without complex functions of its own is not listed" do
      modules = [module("Big", 186, 9), module("Big.SmallError", 186, 0)]
      complexity = own([{"Big", 186}, {"Big.SmallError", 2}])

      assert Metrics.isolated_complexity(modules, complexity, @config, MapSet.new()) == []
    end

    test "modules in excluded (test) files are left out" do
      modules = [module("SomeTest", 0, 0)]
      complexity = own([{"SomeTest", 50}])

      assert Metrics.isolated_complexity(
               modules,
               complexity,
               @config,
               MapSet.new(["lib/SomeTest.ex"])
             ) ==
               []
    end

    test "an empty heatmap gives nothing" do
      assert Metrics.isolated_complexity([], %{}, @config, MapSet.new()) == []
    end
  end

  describe "heatmap with risk_type" do
    setup do
      project = "/tmp/giulia_isolated_#{System.unique_integer([:positive])}"

      # The modules' own complexity comes from their functions in the index.
      for {name, file} <- [
            {"Lonely", "lib/Lonely.ex"},
            {"Hub", "lib/Hub.ex"},
            {"LoneTest", "test/lone_test.exs"}
          ] do
        Giulia.Context.Store.put_ast(project, Path.join(project, file), %{
          modules: [%{name: name, line: 1}],
          functions: [%{name: :f, arity: 0, type: :def, line: 2, complexity: 70, module: name}]
        })
      end

      :ok = Store.rebuild(project, %{})
      version = Store.graph_version(project)

      test_module = %{module("LoneTest", 70, 0) | file: Path.join(project, "test/lone_test.exs")}

      # A cached heatmap of the current graph (Store.graph_version/1).
      heatmap = %{
        modules: [
          %{module("Lonely", 70, 0) | file: Path.join(project, "lib/Lonely.ex")},
          %{module("Hub", 70, 9) | file: Path.join(project, "lib/Hub.ex")},
          test_module
        ],
        count: 3
      }

      :ets.insert(@table, [
        {{:metrics, project}, %{heatmap: {:ok, heatmap}}},
        {{:metrics_version, project}, version}
      ])

      on_exit(fn ->
        Giulia.Context.Store.clear_asts(project)

        for key <- [:graph, :graph_version, :metrics, :metrics_version],
            do: :ets.delete(@table, {key, project})
      end)

      %{project: project, heatmap: heatmap}
    end

    # LoneTest is complex and unused too, but lives in a test file.
    test "returns the isolated modules and the thresholds used", %{project: project} do
      {:ok, result} = Store.heatmap(project, risk_type: "isolated_complexity")

      assert %{
               risk_type: "isolated_complexity",
               thresholds: %{min_complexity: 10, max_fan_in: 1},
               count: 1,
               modules: [%{module: "Lonely", fan_in: 0}]
             } = result
    end

    test "without risk_type the heatmap is unchanged", %{project: project, heatmap: heatmap} do
      assert {:ok, ^heatmap} = Store.heatmap(project, risk_type: nil)
      assert {:ok, ^heatmap} = Store.heatmap(project)
    end

    test "an unknown risk_type is refused", %{project: project} do
      assert {:error, {:unknown_risk_type, "bogus"}} = Store.heatmap(project, risk_type: "bogus")
    end

    test "the MCP tool passes risk_type through and refuses unknown ones", %{project: project} do
      assert {:ok, %{count: 1}} =
               Giulia.MCP.Dispatch.Knowledge.heatmap(%{
                 "path" => project,
                 "risk_type" => "isolated_complexity"
               })

      assert {:ok, %{count: 3}} =
               Giulia.MCP.Dispatch.Knowledge.heatmap(%{"path" => project, "risk_type" => ""})

      assert {:error, message} =
               Giulia.MCP.Dispatch.Knowledge.heatmap(%{"path" => project, "risk_type" => "bogus"})

      assert message =~ "supported: isolated_complexity"
    end
  end
end
