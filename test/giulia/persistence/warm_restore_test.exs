defmodule Giulia.Persistence.WarmRestoreTest do
  @moduledoc """
  Verifies `WarmRestore.run_for/1` repopulates L1 from L2 for a
  synthetic project whose L2 state was seeded directly.

  The goal is to prove the round-trip: a graph persisted to CubDB
  (L2) is visible in `Knowledge.Store.list_projects/0` (L1) after
  `run_for/1`, which is what `GET /api/projects` depends on and
  what was empty after `docker compose restart` before this module
  existed.

  Discovery (`WarmRestore.discover_projects/0`) walks the filesystem
  for `.giulia/cache/cubdb*` directories and is exercised separately
  — it's environment-dependent and not what the regression is about.
  """
  use ExUnit.Case, async: false

  alias Giulia.Context.Indexer
  alias Giulia.Context.Store, as: ContextStore
  alias Giulia.Knowledge.Store, as: KnowledgeStore
  alias Giulia.Persistence.{Store, WarmRestore}

  @knowledge_table :giulia_knowledge_graphs

  setup do
    ensure_started!(ContextStore)
    ensure_started!(KnowledgeStore)
    ensure_started!(Store)
    ensure_started!(Indexer)

    project = "/test/warm_restore_#{System.unique_integer([:positive])}"

    on_exit(fn ->
      :ets.delete(@knowledge_table, {:graph, project})
      :ets.delete(@knowledge_table, {:metrics, project})
      Store.close(project)
    end)

    %{project: project}
  end

  defp ensure_started!(module) do
    case Process.whereis(module) do
      nil -> start_supervised!({module, []})
      _pid -> :ok
    end
  end

  defp seed_l2!(project) do
    graph =
      Graph.new(type: :directed)
      |> Graph.add_vertex("Alpha", :module)
      |> Graph.add_vertex("Beta", :module)
      |> Graph.add_edge("Alpha", "Beta", label: :depends_on)

    {:ok, db} = Store.get_db(project)

    envelope = %{digest: Giulia.Knowledge.CodeDigest.current(), payload: graph}
    CubDB.put(db, {:graph, :serialized}, :erlang.term_to_binary(envelope, [:compressed]))

    graph
  end

  describe "run_for/1" do
    test "repopulates L1 from L2 for a persisted project", %{project: project} do
      seed_l2!(project)

      # Precondition: L1 is empty for this project.
      refute project in KnowledgeStore.list_projects()

      restored = WarmRestore.run_for([project])

      assert restored == [project]

      assert project in KnowledgeStore.list_projects(),
             "restored project must appear in Knowledge.Store.list_projects/0 — " <>
               "that's what /api/projects reads and what was empty after restart"

      [{_, graph}] = :ets.lookup(@knowledge_table, {:graph, project})
      assert "Alpha" in Graph.vertices(graph)
      assert "Beta" in Graph.vertices(graph)
    end

    test "marks Indexer state ready so scan-gated endpoints stop returning 409",
         %{project: project} do
      seed_l2!(project)

      # Precondition: Indexer has no record of this project, so the
      # scan-state gate would classify it as `:not_indexed`.
      pre = Indexer.status(project)
      assert pre.status == :idle
      assert pre.file_count == 0

      WarmRestore.run_for([project])

      post = Indexer.status(project)

      assert post.status == :idle,
             "warm-restore must leave the project ready, not stuck in :scanning/:building"

      assert post.file_count > 0,
             "Helpers.scan_state/1 keys off file_count > 0 to return :ready; " <>
               "without this the 409 not_indexed gate from 075816a hides warm-restored projects"
    end

    # Protects: semantic search, duplicates and style_oracle answered empty
    # after a restart until a forced scan, because the restore left the
    # cached embedding vectors in L2.
    test "restores the cached embeddings", %{project: project} do
      seed_l2!(project)
      entry = %{id: "Alpha", vector: <<0.5::float-32-little>>, metadata: %{module: "Alpha"}}
      {:ok, db} = Store.get_db(project)
      CubDB.put(db, {:embedding, :module}, [entry])

      on_exit(fn -> :ets.delete(ContextStore, {:embedding, :module, project}) end)

      assert ContextStore.get_embeddings(project, :module) == :error
      assert WarmRestore.run_for([project]) == [project]
      assert ContextStore.get_embeddings(project, :module) == {:ok, [entry]}
      assert ContextStore.get_embeddings(project, :function) == :error
    end

    test "returns empty list for projects with no L2 state", %{project: project} do
      # No seed — L2 is empty for this project.
      assert WarmRestore.run_for([project]) == []
      refute project in KnowledgeStore.list_projects()
    end

    test "partial restore across a mixed batch", %{project: project} do
      seeded = project
      unseeded = "/test/warm_restore_unseeded_#{System.unique_integer([:positive])}"

      seed_l2!(seeded)

      restored = WarmRestore.run_for([seeded, unseeded])

      assert restored == [seeded]
      assert seeded in KnowledgeStore.list_projects()
      refute unseeded in KnowledgeStore.list_projects()

      on_exit(fn ->
        :ets.delete(@knowledge_table, {:graph, unseeded})
        :ets.delete(@knowledge_table, {:metrics, unseeded})
        Store.close(unseeded)
      end)
    end
  end

  # A real project root (mix.exs marker) with one source file, whose L2 holds
  # the graph from `seed_l2!/1` and, unless `ast: false`, a cached AST for
  # that file matching `cached_source`.
  defp real_project!(cached_source, opts) do
    project =
      Path.join(System.tmp_dir!(), "giulia_warm_restore_#{System.unique_integer([:positive])}")

    file = Path.join([project, "lib", "subject.ex"])
    File.mkdir_p!(Path.dirname(file))

    File.write!(
      Path.join(project, "mix.exs"),
      "defmodule WarmRestoreSubject.MixProject do\nend\n"
    )

    File.write!(file, cached_source)

    seed_l2!(project)
    {:ok, db} = Store.get_db(project)

    CubDB.put_multi(db, [
      {{:meta, :schema_version}, Keyword.get(opts, :schema_version, Store.schema_version())},
      {{:meta, :build}, Store.current_build()},
      {{:project_files}, [file]}
    ])

    if Keyword.get(opts, :ast, true) do
      CubDB.put_multi(db, [
        {{:ast, file}, Keyword.fetch!(opts, :ast_data)},
        {{:content_hash, file}, :crypto.hash(:sha256, cached_source)}
      ])
    end

    on_exit(fn ->
      ContextStore.clear_asts(project)
      :ets.delete(@knowledge_table, {:graph, project})
      :ets.delete(@knowledge_table, {:metrics, project})
      Store.close(project)
      File.rm_rf(project)
    end)

    {project, file}
  end

  defp cached_modules(project, file) do
    case Map.get(ContextStore.all_asts(project), file) do
      nil -> []
      ast_data -> Enum.map(ast_data[:modules] || [], & &1.name)
    end
  end

  # Polls until the scan the restore started has put `module` in L1 and the
  # Indexer is idle again.
  defp wait_for_scanned_module(project, file, module, attempts \\ 100) do
    cond do
      module in cached_modules(project, file) and Indexer.status(project).status == :idle ->
        :ok

      attempts == 0 ->
        flunk(
          "expected #{module} in L1 after the restore's scan; got #{inspect(cached_modules(project, file))}, " <>
            "Indexer status #{inspect(Indexer.status(project).status)}"
        )

      true ->
        Process.sleep(100)
        wait_for_scanned_module(project, file, module, attempts - 1)
    end
  end

  describe "run_for/1 — AST restore" do
    # Invariant: a project reported ready after restore answers the
    # AST-backed endpoints (modules, module_details, behaviour count).
    test "puts the cached ASTs of unchanged files back into L1 without scanning" do
      source = "defmodule Subject do\n  @callback run() :: :ok\nend\n"

      ast_data = %{
        modules: [%{name: "Subject", line: 1}],
        functions: [],
        callbacks: [%{function: :run, arity: 0, module: "Subject"}]
      }

      {project, file} = real_project!(source, ast_data: ast_data)
      assert cached_modules(project, file) == []

      assert WarmRestore.run_for([project]) == [project]

      assert cached_modules(project, file) == ["Subject"]

      assert Enum.map(Giulia.Context.Store.Query.list_callbacks(project, nil), & &1.module) == [
               "Subject"
             ]

      assert Indexer.status(project).status == :idle
    end

    # Invariant: a file edited while the daemon was down is re-parsed, not
    # served from the cache (or left out) after restore.
    test "scans when a file changed since it was cached" do
      {project, file} =
        real_project!("defmodule Subject do\nend\n",
          ast_data: %{modules: [%{name: "Subject", line: 1}], functions: []}
        )

      File.write!(file, "defmodule Edited do\nend\n")

      assert WarmRestore.run_for([project]) == [project]

      wait_for_scanned_module(project, file, "Edited")
    end

    # Invariant: an AST cache the current build cannot use falls back to a
    # scan instead of leaving the AST-backed endpoints empty.
    test "scans when the AST cache has an incompatible schema version" do
      source = "defmodule Subject do\nend\n"

      {project, file} =
        real_project!(source,
          schema_version: 9999,
          ast_data: %{modules: [%{name: "Stale", line: 1}], functions: []}
        )

      assert WarmRestore.run_for([project]) == [project]

      wait_for_scanned_module(project, file, "Subject")
      refute "Stale" in cached_modules(project, file)
    end

    # Invariant: a restored graph with no AST entries at all still ends with
    # the AST-backed data in L1.
    test "scans when L2 holds a graph but no AST entries" do
      {project, file} = real_project!("defmodule Subject do\nend\n", ast: false)

      assert WarmRestore.run_for([project]) == [project]

      wait_for_scanned_module(project, file, "Subject")
    end

    # Invariant: a restored path that is not a project root (no marker file)
    # stays restored and ready; the refused scan does not change its state.
    test "a graph restored for a path that is not a project root stays ready", %{project: project} do
      seed_l2!(project)

      assert WarmRestore.run_for([project]) == [project]

      assert ContextStore.all_asts(project) == %{}
      assert %{status: :idle, file_count: count} = Indexer.status(project)
      assert count > 0
    end

    # Invariant: a project is reported ready only with its ASTs in L1. The
    # ready mark used to be sent before the AST restore, so AST-backed
    # answers (and the freshness check) in between read an empty index.
    test "the ASTs are in L1 when the Indexer receives the ready mark" do
      {project, file} =
        real_project!("defmodule Subject do\nend\n",
          ast_data: %{modules: [%{name: "Subject", line: 1}], functions: []}
        )

      test_pid = self()

      # Runs inside the Indexer as each message arrives.
      hook = fn state, event, _proc ->
        case event do
          {:in, {:"$gen_cast", {:register_warm_restored, ^project, _count}}} ->
            send(test_pid, {:asts_at_ready, Map.has_key?(ContextStore.all_asts(project), file)})

          _ ->
            :ok
        end

        state
      end

      :ok = :sys.install(Indexer, {hook, nil})

      try do
        assert WarmRestore.run_for([project]) == [project]
        assert_receive {:asts_at_ready, true}, 2_000
      after
        :sys.remove(Indexer, hook)
      end
    end

    # Invariant: the AST cache is checked once per restore. The scan the
    # restore starts for changed files used to check the whole cache again
    # before reaching the same list of changed files.
    test "a changed file is re-indexed without a second cache check" do
      {project, file} =
        real_project!("defmodule Subject do\nend\n",
          ast_data: %{modules: [%{name: "Subject", line: 1}], functions: []}
        )

      File.write!(file, "defmodule Edited do\nend\n")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert WarmRestore.run_for([project]) == [project]
          wait_for_scanned_module(project, file, "Edited")
        end)

      assert length(String.split(log, "Cache restore for #{project}:")) - 1 == 1
    end

    # Invariant: a project whose scan is running is left to that scan, which
    # checks the AST cache itself; the restore does not check it in parallel.
    test "leaves the AST cache of a project being scanned to its scan" do
      {project, file} =
        real_project!("defmodule Subject do\nend\n",
          ast_data: %{modules: [%{name: "Subject", line: 1}], functions: []}
        )

      File.write!(file, "defmodule Edited do\nend\n")
      scanning = %{status: :scanning, last_scan: nil, file_count: 0}

      :sys.replace_state(Indexer, fn state ->
        %{state | projects: Map.put(state.projects, project, scanning)}
      end)

      on_exit(fn ->
        :sys.replace_state(Indexer, fn state ->
          %{state | projects: Map.delete(state.projects, project)}
        end)
      end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert WarmRestore.run_for([project]) == [project]
        end)

      refute log =~ "Cache restore for #{project}:"
      assert cached_modules(project, file) == []
      assert %{status: :scanning} = Indexer.status(project)
    end

    test "an empty project list restores nothing" do
      assert WarmRestore.run_for([]) == []
    end

    test "nil is rejected rather than treated as no projects" do
      assert_raise FunctionClauseError, fn -> WarmRestore.run_for(nil) end
    end
  end

  describe "discover_projects/0" do
    test "returns a list (environment-dependent content)" do
      # Shape check only — actual content depends on the filesystem.
      # In-container tests may find persisted projects under /projects;
      # dev-machine tests may find none. Either is valid.
      result = WarmRestore.discover_projects()
      assert is_list(result)
      assert Enum.all?(result, &is_binary/1)
    end
  end
end
