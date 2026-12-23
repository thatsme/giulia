defmodule Giulia.Knowledge.Store.ReaderEnrichmentTest do
  @moduledoc """
  Tests for Build 138 enrichments to all_modules/1 and all_functions/1:
  - complexity_score, dep_in, dep_out on modules
  - complexity on functions
  """
  use ExUnit.Case, async: false

  alias Giulia.Knowledge.Store

  alias Giulia.AST.Processor
  alias Giulia.Context.Store, as: ContextStore

  # Parsed by the real processor: functions are a list of the file, not of its
  # module entries.
  @sources %{
    "alpha.ex" => """
    defmodule Alpha do
      import Beta

      def do_work(x) do
        if x > 1 do
          case x do
            2 -> :two
            _ -> helper()
          end
        end
      end

      defp helper, do: :ok

      defmodule Inner do
        def pick(x, default \\\\ nil)
        def pick(nil, default), do: default
        def pick(x, _default), do: if(x, do: x, else: :none)
      end
    end
    """,
    "beta.ex" => """
    defmodule Beta do
      def serve(a, b), do: if(a, do: b, else: a)
    end
    """,
    "gamma.ex" => """
    defmodule Gamma do
      import Alpha
      import Beta
    end
    """
  }

  setup do
    if :ets.whereis(ContextStore) == :undefined do
      :ets.new(ContextStore, [:named_table, :public, :set, read_concurrency: true])
    end

    project =
      Path.join(System.tmp_dir!(), "reader_enrichment_#{System.unique_integer([:positive])}")

    File.mkdir_p!(project)

    ast_data =
      Map.new(@sources, fn {name, source} ->
        path = Path.join(project, name)
        File.write!(path, source)
        {:ok, data} = Processor.analyze_file(path)
        ContextStore.put_ast(project, path, data)
        {path, data}
      end)

    :ok = Store.rebuild(project, ast_data)

    on_exit(fn ->
      ContextStore.clear_asts(project)
      :ets.delete(:giulia_knowledge_graphs, {:graph, project})
      :ets.delete(:giulia_knowledge_graphs, {:metrics, project})
      File.rm_rf!(project)
    end)

    %{project: project}
  end

  # What `GET /api/index/complexity` answers: the values L3 must get too.
  defp indexed_complexity(project) do
    for f <- ContextStore.Query.list_functions(project, nil),
        into: %{},
        do: {"#{f.module}.#{f.name}/#{f.arity}", f.complexity}
  end

  # ============================================================================
  # all_modules/1 — enriched fields
  # ============================================================================

  describe "all_modules/1 enriched" do
    test "returns complexity_score for each module", %{project: project} do
      {:ok, modules} = Store.all_modules(project)

      alpha = Enum.find(modules, &(&1.name == "Alpha"))
      assert alpha != nil
      by_function = indexed_complexity(project)
      assert by_function["Alpha.do_work/1"] > 0
      assert alpha.complexity_score == by_function["Alpha.do_work/1"]

      beta = Enum.find(modules, &(&1.name == "Beta"))
      assert beta != nil
      assert beta.complexity_score == 1

      # A nested module's functions are its own, not its file's.
      inner = Enum.find(modules, &(&1.name == "Alpha.Inner"))
      assert inner.complexity_score == by_function["Alpha.Inner.pick/2"]
    end

    test "returns zero complexity_score for module with no functions", %{project: project} do
      {:ok, modules} = Store.all_modules(project)
      gamma = Enum.find(modules, &(&1.name == "Gamma"))
      assert gamma != nil
      assert gamma.complexity_score == 0
    end

    test "returns dep_in and dep_out for each module", %{project: project} do
      {:ok, modules} = Store.all_modules(project)

      # Alpha imports Beta, so dep_out >= 1
      alpha = Enum.find(modules, &(&1.name == "Alpha"))
      assert is_integer(alpha.dep_in)
      assert is_integer(alpha.dep_out)
      assert alpha.dep_out >= 1

      # Beta is imported by Alpha and Gamma, so dep_in >= 2
      beta = Enum.find(modules, &(&1.name == "Beta"))
      assert beta.dep_in >= 2

      # Gamma imports Alpha and Beta, so dep_out >= 2
      gamma = Enum.find(modules, &(&1.name == "Gamma"))
      assert gamma.dep_out >= 2
    end

    # A behaviour points to its callbacks; dep_out counts modules only.
    @tag :tmp_dir
    test "dep_out leaves out the functions a module dispatches to", %{tmp_dir: project} do
      path = Path.join(project, "server.ex")

      File.write!(path, """
      defmodule DepOut.Server do
        use GenServer
        def init(arg), do: {:ok, arg}
      end
      """)

      {:ok, data} = Giulia.AST.Processor.analyze_file(path)
      :ok = Store.rebuild(project, %{path => data})
      on_exit(fn -> :ets.delete(:giulia_knowledge_graphs, {:graph, project}) end)

      {:ok, modules} = Store.all_modules(project)
      assert %{dep_out: 0} = Enum.find(modules, &(&1.name == "GenServer"))
    end

    test "returns function_count for enriched modules", %{project: project} do
      {:ok, modules} = Store.all_modules(project)

      alpha = Enum.find(modules, &(&1.name == "Alpha"))
      assert alpha[:function_count] == 2

      beta = Enum.find(modules, &(&1.name == "Beta"))
      assert beta[:function_count] == 1

      gamma = Enum.find(modules, &(&1.name == "Gamma"))
      assert gamma[:function_count] == 0

      # Clauses of one function count once.
      inner = Enum.find(modules, &(&1.name == "Alpha.Inner"))
      assert inner[:function_count] == 1
    end

    test "returns the file and line of each module", %{project: project} do
      {:ok, modules} = Store.all_modules(project)
      inner = Enum.find(modules, &(&1.name == "Alpha.Inner"))
      assert %{path: path, line: 15} = inner
      assert path == Path.join(project, "alpha.ex")
    end

    test "every module has all enriched keys", %{project: project} do
      {:ok, modules} = Store.all_modules(project)

      Enum.each(modules, fn mod ->
        assert Map.has_key?(mod, :name), "missing :name"
        assert Map.has_key?(mod, :complexity_score), "missing :complexity_score on #{mod.name}"
        assert Map.has_key?(mod, :dep_in), "missing :dep_in on #{mod.name}"
        assert Map.has_key?(mod, :dep_out), "missing :dep_out on #{mod.name}"
      end)
    end
  end

  # ============================================================================
  # all_functions/1 — enriched fields
  # ============================================================================

  describe "all_functions/1 enriched" do
    test "returns the indexed complexity of each function", %{project: project} do
      {:ok, functions} = Store.all_functions(project)
      returned = Map.new(functions, &{&1.name, &1.complexity})
      indexed = indexed_complexity(project)

      assert Map.take(returned, Map.keys(indexed)) == indexed
      assert returned["Beta.serve/2"] == 1

      # The shorter arity of a default argument has no body of its own.
      assert returned["Alpha.Inner.pick/1"] == 0
    end

    test "every function has complexity key", %{project: project} do
      {:ok, functions} = Store.all_functions(project)

      Enum.each(functions, fn func ->
        assert Map.has_key?(func, :complexity), "missing :complexity on #{func.name}"
        assert is_integer(func.complexity)
      end)
    end

    test "functions include module, function name, and arity", %{project: project} do
      {:ok, functions} = Store.all_functions(project)

      Enum.each(functions, fn func ->
        assert Map.has_key?(func, :name)
        assert Map.has_key?(func, :module)
        assert Map.has_key?(func, :arity)
      end)
    end
  end

  # ============================================================================
  # Adversarial — edge cases
  # ============================================================================

  describe "all_modules/1 adversarial" do
    test "returns empty list for project with no graph" do
      {:ok, modules} = Store.all_modules("/nonexistent/project/#{:rand.uniform(100_000)}")
      assert modules == []
    end
  end

  describe "all_functions/1 adversarial" do
    test "returns empty list for project with no graph" do
      {:ok, functions} = Store.all_functions("/nonexistent/project/#{:rand.uniform(100_000)}")
      assert functions == []
    end
  end
end
