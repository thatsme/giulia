defmodule Giulia.Storage.Arcade.IndexerTest do
  use ExUnit.Case, async: false

  alias Giulia.Storage.Arcade.{Client, Indexer}

  setup_all do
    Client.create_db()
    Client.ensure_schema()
    :ok
  end

  # ============================================================================
  # snapshot/2 — gold path (ArcadeDB is running, graph may be empty)
  # ============================================================================

  describe "snapshot/2" do
    test "succeeds with empty graph for unknown project" do
      {:ok, result} =
        Indexer.snapshot("/test/indexer_empty_#{System.unique_integer([:positive])}", 138)

      assert result.modules.ok == 0
      assert result.functions.ok == 0
      assert result.function_call_edges.ok == 0
      assert result.module_edges.ok == 0
    end

    test "returns ok tuple with module/function/edge counts" do
      {:ok, result} = Indexer.snapshot("/test/indexer_shape", 138)
      assert is_map(result.modules)
      assert is_map(result.functions)
      assert is_map(result.function_call_edges)
      assert is_map(result.module_edges)
      assert Map.has_key?(result.modules, :ok)
      assert Map.has_key?(result.modules, :error)
    end

    # Invariant: the metrics of the index reach ArcadeDB, not the defaults of
    # the upserts.
    @tag :tmp_dir
    test "writes the metrics of modules and functions", %{tmp_dir: project} do
      path = Path.join(project, "subject.ex")

      File.write!(path, """
      defmodule Snap.Subject do
        alias Snap.Other
        def pick(x), do: if(x, do: Other.run(x), else: helper())
        defp helper, do: :ok
      end

      defmodule Snap.Other do
        def run(x), do: x
      end
      """)

      {:ok, data} = Giulia.AST.Processor.analyze_file(path)
      Giulia.Context.Store.put_ast(project, path, data)
      :ok = Giulia.Knowledge.Store.rebuild(project, %{path => data})

      on_exit(fn ->
        Giulia.Context.Store.clear_asts(project)
        :ets.delete(:giulia_knowledge_graphs, {:graph, project})
      end)

      {:ok, _} = Indexer.snapshot(project, 138)

      {:ok, modules} =
        Client.query("SELECT FROM Module WHERE project = :p AND build_id = 138", "sql", %{
          p: project
        })

      assert %{"complexity_score" => 1, "function_count" => 2, "dep_out" => dep_out} =
               Enum.find(modules, &(&1["name"] == "Snap.Subject"))

      assert dep_out > 0
      assert %{"dep_in" => dep_in} = Enum.find(modules, &(&1["name"] == "Snap.Other"))
      assert dep_in > 0

      {:ok, functions} =
        Client.query("SELECT name, complexity FROM Function WHERE project = :p", "sql", %{
          p: project
        })

      assert %{"Snap.Subject.pick/1" => 1, "Snap.Subject.helper/0" => 0} =
               Map.new(functions, &{&1["name"], &1["complexity"]})
    end
  end

  # ============================================================================
  # snapshot/2 — adversarial
  # ============================================================================

  describe "snapshot/2 adversarial" do
    test "handles zero build_id without crashing" do
      assert {:ok, _} = Indexer.snapshot("/test/indexer_zero", 0)
    end

    test "handles negative build_id without crashing" do
      assert {:ok, _} = Indexer.snapshot("/test/indexer_neg", -1)
    end

    test "handles very large build_id without crashing" do
      assert {:ok, _} = Indexer.snapshot("/test/indexer_large", 999_999_999)
    end

    test "handles empty project path without crashing" do
      assert {:ok, _} = Indexer.snapshot("", 1)
    end
  end

  describe "reconcile_now/0 — closes the silent-loss gap" do
    test "snapshots a project whose current build is missing from ArcadeDB" do
      # Inject a graph with one module vertex so the snapshot actually
      # writes a row to ArcadeDB (an empty graph would write zero modules
      # and Client.list_builds would never return our build_id, defeating
      # the second-pass idempotency check).
      project = "/test/reconcile_#{System.unique_integer([:positive])}"

      graph =
        Graph.new(type: :directed)
        |> Graph.add_vertex("Reconcile.TestModule", [:module])

      :ets.insert(:giulia_knowledge_graphs, {{:graph, project}, graph})

      on_exit(fn ->
        :ets.delete(:giulia_knowledge_graphs, {{:graph, project}})
      end)

      # Pre-condition: ArcadeDB has no record of this project for any build.
      current_build = Giulia.Version.build()
      {:ok, builds_before} = Client.list_builds(project)
      refute Enum.any?(builds_before, &(&1["build_id"] == current_build))

      reconciled = Indexer.reconcile_now()

      assert {^project, ^current_build} =
               Enum.find(reconciled, fn {p, _} -> p == project end)

      # Second pass is a no-op because the snapshot is now present.
      assert Indexer.reconcile_now()
             |> Enum.find(fn {p, _} -> p == project end) == nil
    end
  end
end
