defmodule Giulia.Monitor.PanelsTest do
  @moduledoc """
  The panel data the monitor interface reads from the worker: answers
  from the indexed graph, and every failure returned as data (missing
  path, project not ready, unknown module, depth out of range, unknown
  analysis), never raised across `:erpc`.
  """
  use ExUnit.Case, async: false

  alias Giulia.Context.Indexer
  alias Giulia.Monitor.{Notices, Panels}

  # A -> B -> C -> A is a cycle; D depends on nothing; the module in
  # test/ depends on A; S implements GenServer, a module outside the
  # project.
  @files %{
    "lib/a.ex" => "defmodule PanelsFx.A do\n  def run, do: PanelsFx.B.run()\nend\n",
    "lib/b.ex" => "defmodule PanelsFx.B do\n  def run, do: PanelsFx.C.run()\nend\n",
    "lib/c.ex" => "defmodule PanelsFx.C do\n  def run, do: PanelsFx.A.run()\nend\n",
    "lib/d.ex" => "defmodule PanelsFx.D do\n  def alone, do: :ok\nend\n",
    "lib/s.ex" =>
      "defmodule PanelsFx.S do\n  use GenServer\n  def init(arg), do: {:ok, arg}\nend\n",
    "test/support/t.ex" => "defmodule PanelsFx.T do\n  def go, do: PanelsFx.A.run()\nend\n"
  }

  setup_all do
    project = Path.join(System.tmp_dir!(), "giulia_panels_#{System.unique_integer([:positive])}")

    for {rel, source} <- @files do
      file = Path.join(project, rel)
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, source)
    end

    # No mix.exs: the scan skips the compile step and stays quick.
    File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")
    :ok = Indexer.scan(project)
    wait_until(fn -> match?({:ok, _}, Panels.neighbourhood(project, "PanelsFx.A")) end)

    on_exit(fn -> File.rm_rf!(project) end)
    %{project: project}
  end

  describe "neighbourhood/3" do
    test "depth 1 reaches modules on both sides of an edge", %{project: p} do
      {:ok, view} = Panels.neighbourhood(p, "PanelsFx.B")

      assert distances(view) == %{"PanelsFx.A" => 1, "PanelsFx.B" => 0, "PanelsFx.C" => 1}
      assert Enum.find(view.nodes, &(&1.id == "PanelsFx.B")).file == "lib/b.ex"
    end

    test "depth 0 is the focus alone, with the edges touching it", %{project: p} do
      {:ok, view} = Panels.neighbourhood(p, "PanelsFx.B", depth: 0)

      assert distances(view) == %{"PanelsFx.B" => 0}
      assert view.edges != []
      assert Enum.all?(view.edges, &("PanelsFx.B" in [&1.source, &1.target]))
    end

    test "an excluded prefix leaves out its modules and the walk through them", %{project: p} do
      {:ok, all} = Panels.neighbourhood(p, "PanelsFx.A")
      assert Map.has_key?(distances(all), "PanelsFx.T")

      {:ok, view} = Panels.neighbourhood(p, "PanelsFx.A", exclude: ["test/"])
      refute Map.has_key?(distances(view), "PanelsFx.T")
    end

    test "the focus stays even when its own file is excluded", %{project: p} do
      {:ok, view} = Panels.neighbourhood(p, "PanelsFx.T", exclude: ["test/"])

      assert distances(view) == %{"PanelsFx.A" => 1, "PanelsFx.T" => 0}
    end

    test "an empty exclusion list excludes nothing", %{project: p} do
      assert Panels.neighbourhood(p, "PanelsFx.A", exclude: []) ==
               Panels.neighbourhood(p, "PanelsFx.A")
    end

    test "modules outside the project are left out unless asked for", %{project: p} do
      {:ok, view} = Panels.neighbourhood(p, "PanelsFx.S")
      assert distances(view) == %{"PanelsFx.S" => 0}

      {:ok, with_external} = Panels.neighbourhood(p, "PanelsFx.S", include_external: true)
      assert %{"GenServer" => 1} = distances(with_external)
      assert Enum.find(with_external.nodes, &(&1.id == "GenServer")).file == nil
    end

    test "a module outside the project can still be the focus", %{project: p} do
      {:ok, view} = Panels.neighbourhood(p, "GenServer")
      assert distances(view) == %{"GenServer" => 0, "PanelsFx.S" => 1}
    end

    test "a module with no edges is answered alone", %{project: p} do
      {:ok, view} = Panels.neighbourhood(p, "PanelsFx.D", depth: 3)

      assert distances(view) == %{"PanelsFx.D" => 0}
      assert view.edges == []
    end

    test "depth outside 0..max is refused", %{project: p} do
      for depth <- [-1, Panels.max_depth() + 1, nil, "1", 1.0] do
        assert Panels.neighbourhood(p, "PanelsFx.A", depth: depth) ==
                 {:error, {:invalid_depth, depth}}
      end
    end

    test "a module not in the graph is not_found", %{project: p} do
      assert Panels.neighbourhood(p, "PanelsFx.Nope") == {:error, {:not_found, "PanelsFx.Nope"}}
      assert Panels.neighbourhood(p, "") == {:error, {:not_found, ""}}
    end

    test "no path, or a project never indexed, is reported as such" do
      assert Panels.neighbourhood(nil, "PanelsFx.A") == {:error, :missing_path}
      assert Panels.neighbourhood("", "PanelsFx.A") == {:error, :missing_path}

      assert {:not_ready, %{state: :not_indexed}} =
               Panels.neighbourhood(never_indexed(), "PanelsFx.A")
    end
  end

  describe "modules/1" do
    test "lists the project's own modules only", %{project: p} do
      assert Panels.modules(p) ==
               {:ok, ~w(PanelsFx.A PanelsFx.B PanelsFx.C PanelsFx.D PanelsFx.S PanelsFx.T)}
    end

    test "no path, or a project never indexed, is reported as such" do
      assert Panels.modules(nil) == {:error, :missing_path}
      assert {:not_ready, _} = Panels.modules(never_indexed())
    end
  end

  describe "module_details/2" do
    test "answers the module's heatmap entry and details text", %{project: p} do
      {:ok, details} = Panels.module_details(p, "PanelsFx.A")

      assert details.module == "PanelsFx.A"
      assert details.heatmap.module == "PanelsFx.A"
      assert details.details =~ "PanelsFx.A"
      assert is_list(details.hot_spots)
    end

    test "a module not in the graph is not_found", %{project: p} do
      assert Panels.module_details(p, "PanelsFx.Nope") == {:error, {:not_found, "PanelsFx.Nope"}}
    end

    test "no path is reported as such" do
      assert Panels.module_details(nil, "PanelsFx.A") == {:error, :missing_path}
    end

    # Protects: the module panel shows the external-tool findings on the
    # module and its functions, errors first, each with its tool; the
    # status panel lists the ingests.
    test "tool findings on the module and its functions", %{project: p} do
      finding = fn severity, function, message ->
        %{
          scope: :function,
          module: "PanelsFx.A",
          function: function,
          arity: 0,
          severity: severity,
          check: "Check",
          message: message,
          line: 2
        }
      end

      {:ok, _} =
        Giulia.Enrichment.Writer.replace_for(:sobelow, p, [
          finding.(:info, "run", "low"),
          finding.(:error, "run", "high")
        ])

      {:ok, _} = Giulia.Enrichment.Writer.replace_for(:coverage, p, [finding.(:warning, "run", "uncovered")])

      {:ok, %{findings: findings}} = Panels.module_details(p, "PanelsFx.A")

      assert findings.tools == [:coverage, :sobelow]
      assert Enum.map(findings.list, &{&1.tool, &1.message}) == [
               {:sobelow, "high"},
               {:coverage, "uncovered"},
               {:sobelow, "low"}
             ]

      {:ok, %{findings: %{list: []}}} = Panels.module_details(p, "PanelsFx.D")
      {:ok, %{ingests: ingests}} = Panels.status(p)
      assert Enum.map(ingests, & &1.tool) == [:coverage, :sobelow]
    end
  end

  describe "analysis/2" do
    test "cycles name the modules of the cycle", %{project: p} do
      {:ok, result} = Panels.analysis(p, :cycles)

      assert result.kind == :cycles
      assert result.modules == ["PanelsFx.A", "PanelsFx.B", "PanelsFx.C"]
    end

    test "every analysis but duplicates answers on an indexed project", %{project: p} do
      for kind <- Panels.analyses() -- [:duplicates] do
        assert {:ok, %{kind: ^kind, modules: modules, result: %{}}} = Panels.analysis(p, kind)
        assert is_list(modules)
      end
    end

    test "duplicates without embeddings is an error message, not a crash", %{project: p} do
      case Panels.analysis(p, :duplicates) do
        {:ok, %{kind: :duplicates, modules: modules}} ->
          assert is_list(modules)

        {:error, message} ->
          assert message == Giulia.Knowledge.Facade.embedding_unavailable_message()
      end
    end

    test "an unknown analysis is refused", %{project: p} do
      assert Panels.analysis(p, :nope) == {:error, {:unknown_analysis, :nope}}
      assert Panels.analysis(p, "cycles") == {:error, {:unknown_analysis, "cycles"}}
      assert Panels.analysis(p, nil) == {:error, {:unknown_analysis, nil}}
    end

    test "no path is reported as such" do
      assert Panels.analysis(nil, :cycles) == {:error, :missing_path}
    end
  end

  describe "status/1" do
    test "a ready project has its graph counts", %{project: p} do
      {:ok, %{status: status, stats: stats}} = Panels.status(p)

      assert status.status == :idle
      assert stats.vertices > 0
    end

    test "a project never indexed has a status, no counts and no scans" do
      assert {:ok, %{stats: nil, metrics_ready: false, scans: [], ingests: []}} =
               Panels.status(never_indexed())
    end

    # Protects: panel C lists the scans the Indexer ran for the project,
    # with the files it indexed.
    test "a scanned project lists its scan, newest first", %{project: p} do
      {:ok, %{scans: [latest | _]}} = Panels.status(p)

      assert latest.kind in ["scan", "forced scan"]
      assert latest.outcome == "ok"
      assert latest.files > 0
      assert is_integer(latest.duration_ms)
    end

    # Protects: the page can tell "ready" from "ready with its metrics", so
    # it does not ask for metrics while the warm-up computes them.
    test "metrics are ready once the heatmap of the current graph is cached", %{project: p} do
      {:ok, _} = Panels.analysis(p, :isolated_complexity)
      assert {:ok, %{metrics_ready: true}} = Panels.status(p)
    end
  end

  describe "supervision/1" do
    test "a project without supervisors has an empty tree", %{project: p} do
      assert {:ok, %{roots: [], supervisor_count: 0}} = Panels.supervision(p)
    end

    # Protects: panel G reads the tree the knowledge endpoint serves, with
    # each supervisor's children in start order.
    test "a supervisor and its children, in start order" do
      project =
        Path.join(System.tmp_dir!(), "giulia_panels_sup_#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(project, "lib"))
      File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")

      File.write!(Path.join(project, "lib/sup.ex"), """
      defmodule SupFx.Sup do
        use Supervisor
        def init(_arg) do
          children = [SupFx.First, {SupFx.Second, restart: :temporary}]
          Supervisor.init(children, strategy: :rest_for_one)
        end
      end
      """)

      on_exit(fn -> File.rm_rf!(project) end)
      :ok = Indexer.scan(project)
      wait_until(fn -> match?({:ok, _}, Panels.supervision(project)) end)

      {:ok, tree} = Panels.supervision(project)

      assert [%{key: "SupFx.Sup", children: [first, second]}] = tree.roots
      assert first.key == "SupFx.First" and second.key == "SupFx.Second"
      assert Enum.all?(tree.edges, &(&1.strategy == "rest_for_one"))
    end

    test "no path, or a project never indexed, is reported as such" do
      assert Panels.supervision(nil) == {:error, :missing_path}
      assert {:not_ready, _} = Panels.supervision(never_indexed())
    end
  end

  describe "notices" do
    test "a rebuilt graph is announced on this node's topic", %{project: p} do
      :ok = Notices.subscribe_graph(node())
      :ok = Indexer.scan(p, force: true)

      assert_receive {:graph_ready, ^p}, 30_000
      wait_until(fn -> match?({:ok, _}, Panels.neighbourhood(p, "PanelsFx.A")) end)
    end

    # Protects: after a scoring edit, open pages are told when the metrics
    # recomputed from the new values are ready.
    test "recomputing the metrics announces each project when ready", %{project: p} do
      :ok = Notices.subscribe_graph(node())
      :ok = Giulia.Knowledge.Store.recompute_metrics()

      assert_receive {:graph_ready, ^p}, 30_000
      assert {:ok, %{metrics_ready: true}} = Panels.status(p)
    end

    test "a recorded event is published on this node's topic" do
      :ok = Notices.subscribe_events(node())
      Giulia.Monitor.Store.push(%{event: "panels.test", marker: make_ref()})

      assert_receive {:monitor_event, %{event: "panels.test"}}, 1_000
    end

    test "another node's topic receives nothing from this node" do
      :ok = Notices.subscribe_events(:other@nowhere)
      Giulia.Monitor.Store.push(%{event: "panels.other"})

      refute_receive {:monitor_event, %{event: "panels.other"}}, 200
    end
  end

  # A fresh path per call: asking about a path can start work for it
  # (a rebuild from cache), which would change what the next ask sees.
  defp never_indexed, do: "/projects/never_indexed_#{System.unique_integer([:positive])}"

  defp distances(view), do: Map.new(view.nodes, &{&1.id, &1.distance})

  defp wait_until(fun, attempts \\ 600) do
    cond do
      fun.() -> :ok
      attempts > 0 -> Process.sleep(50) && wait_until(fun, attempts - 1)
      true -> flunk("condition never met")
    end
  end
end
