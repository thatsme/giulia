defmodule Giulia.Context.IndexerTest do
  @moduledoc """
  Tests for Context.Indexer — background AST scanner.

  Tests cover: status, ignored path detection, scan triggering.
  Does NOT test full project scanning (side-effects on Store).
  """
  use ExUnit.Case, async: false

  alias Giulia.Context.Indexer

  describe "status/0" do
    test "returns a map with expected keys" do
      status = Indexer.status()
      assert is_map(status)
      assert Map.has_key?(status, :status)
      assert Map.has_key?(status, :project_path)
      assert Map.has_key?(status, :file_count)
    end

    test "status is one of the declared scan_status states" do
      # Pinned to `@type scan_status` in indexer.ex, which declares five states.
      # The list previously omitted `:building` — the post-scan graph-build
      # phase — so this snapshot assertion raced against any concurrently
      # building project and failed whenever it caught one. Anything that makes
      # graph construction slower widens that window; the assertion, not the
      # timing, was the bug.
      %{status: s} = Indexer.status()
      assert s in [:idle, :scanning, :building, :empty, :failed]
    end
  end

  describe "scan task death" do
    # The scan task blocks in Context.Store.clear_asts/1 → Persistence.Writer
    # while the Writer is suspended — the same wedge seen in production when
    # clear_project exceeded its 30s timeout. Killing the blocked task is a
    # real process death, observed only through the public status/1.
    setup do
      project =
        Path.join(System.tmp_dir!(), "giulia_scan_death_#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(project, "lib"))
      File.write!(Path.join(project, "mix.exs"), "defmodule ScanDeath.MixProject do\nend\n")
      File.write!(Path.join(project, "lib/a.ex"), "defmodule ScanDeath.A do\nend\n")

      writer = Process.whereis(Giulia.Persistence.Writer)

      on_exit(fn ->
        if Process.alive?(writer), do: :sys.resume(writer)
        File.rm_rf!(project)
      end)

      %{project: project, writer: writer}
    end

    # Protects: a dead scan task moves the project to :failed with a reason,
    # instead of leaving it :scanning (409 on every endpoint) until restart.
    test "a scan whose task dies reports :failed, not :scanning forever", ctx do
      :sys.suspend(ctx.writer)
      [task] = start_blocked_scan(ctx.project)

      Process.exit(task, :kill)

      assert %{status: :failed, error: error} = wait_for_status(ctx.project, :failed)
      assert error =~ "killed"
      assert {:not_indexed, reason} = Giulia.Daemon.Helpers.scan_state(ctx.project)
      assert reason =~ "last scan failed"
    end

    # Protects: :failed is not terminal — a new scan resets status and error.
    test "a new scan after a failure starts clean", ctx do
      :sys.suspend(ctx.writer)
      [first] = start_blocked_scan(ctx.project)
      Process.exit(first, :kill)
      wait_for_status(ctx.project, :failed)

      [second] = start_blocked_scan(ctx.project)

      status = Indexer.status(ctx.project)
      assert status.status == :scanning
      refute Map.has_key?(status, :error)

      Process.exit(second, :kill)
      wait_for_status(ctx.project, :failed)
    end

    # Protects: one scan per project at a time. A second request, forced
    # or not, while a scan runs must not start another task: two scans of
    # one project ran two compiles, graph builds and embedding runs.
    test "a scan request while a scan runs starts no second scan", ctx do
      :sys.suspend(ctx.writer)
      [running] = start_blocked_scan(ctx.project)

      for force? <- [false, true] do
        before = Task.Supervisor.children(Giulia.TaskSupervisor)
        :ok = Indexer.scan(ctx.project, force: force?)
        # A call after the cast: the cast has been handled when it returns.
        assert %{status: :scanning} = Indexer.status(ctx.project)
        assert Task.Supervisor.children(Giulia.TaskSupervisor) -- before == []
      end

      Process.exit(running, :kill)
      wait_for_status(ctx.project, :failed)
    end

    # Protects: a warm-restore registration must not report a project
    # :idle while its scan is still running.
    test "a warm-restore registration does not end a running scan", ctx do
      :sys.suspend(ctx.writer)
      [running] = start_blocked_scan(ctx.project)

      Indexer.register_warm_restored(ctx.project, 5)

      assert %{status: :scanning, file_count: 0} = Indexer.status(ctx.project)

      Process.exit(running, :kill)
      wait_for_status(ctx.project, :failed)
    end
  end

  describe "compile outcome in status" do
    setup do
      project =
        Path.join(System.tmp_dir!(), "giulia_compile_#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(project, "lib"))

      on_exit(fn ->
        File.rm_rf!(project)
        File.rm_rf!(Indexer.giulia_build_path(project))
      end)

      %{project: project}
    end

    # Protects: a failed xref compile is reported, with its exit code and
    # the error from the compiler output, instead of only being logged
    # while the graph is built from BEAM files of an earlier compile. A
    # later successful compile replaces it.
    test "a failing compile reports failed, a fixed one reports ok", %{project: project} do
      write_mix_project(project)
      # Parses fine, so the scan indexes it; raises when compiled. The
      # 600 characters printed first push the error past the start of the
      # output, as dependency compile lines do: `output` must keep the end.
      File.write!(
        Path.join(project, "lib/a.ex"),
        "defmodule CompileOutcome.A do\n  IO.puts(String.duplicate(\"x\", 600))\n" <>
          "  raise \"compile-time failure in fixture\"\nend\n"
      )

      :ok = Indexer.scan(project, force: true)
      failed = wait_for_compile(project, "failed")

      assert is_integer(failed.exit_code) and failed.exit_code != 0
      assert failed.output =~ "compile-time failure in fixture"
      assert %DateTime{} = failed.at
      # Protects: only a successful compile vouches for the .beam files.
      assert Indexer.compiled_since(project) == nil
      # The route and the MCP tool both render status_with_cache/1.
      assert %{compile: %{status: "failed"}} = Indexer.status_with_cache(project)

      File.write!(
        Path.join(project, "lib/a.ex"),
        "defmodule CompileOutcome.A do\n  def a, do: :ok\nend\n"
      )

      # The graph build after the compile still holds the scan lock.
      wait_for_status(project, :idle, 3_000)
      before = System.os_time(:second)
      :ok = Indexer.scan(project, force: true)
      assert %{exit_code: 0, output: nil, at: at} = wait_for_compile(project, "ok")

      # The start of the compile, not its end: at or after the scan
      # request, at or before the reported completion.
      since = Indexer.compiled_since(project)
      assert is_integer(since)
      assert since >= before and since <= DateTime.to_unix(at)
    end

    # Protects: a project with no mix.exs is reported as skipped, not as a
    # successful compile it never had.
    test "a project without mix.exs reports skipped", %{project: project} do
      File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")
      File.write!(Path.join(project, "lib/a.ex"), "defmodule CompileOutcome.B do\nend\n")

      :ok = Indexer.scan(project, force: true)
      assert %{exit_code: nil, at: %DateTime{}} = wait_for_compile(project, "skipped")
    end

    # Protects: a project restored from cache, or never seen, has had no
    # compile in this daemon's lifetime and must not claim one.
    test "a project with no compile in this lifetime reports not_run", %{project: project} do
      assert %{compile: %{status: "not_run", at: nil}} = Indexer.status(project)
      assert Indexer.compiled_since(project) == nil

      Indexer.register_warm_restored(project, 1)

      assert %{status: :idle, compile: %{status: "not_run", exit_code: nil}} =
               Indexer.status(project)
    end
  end

  describe "ready means the graph exists" do
    setup do
      project =
        Path.join(System.tmp_dir!(), "giulia_ready_#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(project, "lib"))
      on_exit(fn -> File.rm_rf!(project) end)
      %{project: project}
    end

    # Protects: a project is reported :idle (ready) only once its graph is
    # published. The graph used to be built in the background after the
    # project was already :idle, so readers and restarts in that window
    # saw no graph, or lost it.
    test "a scan stays :building until its graph is published", %{project: project} do
      # No mix.exs: the compile step is skipped, so the test is quick.
      File.write!(Path.join(project, "GIULIA.md"), "# fixture\n")
      File.write!(Path.join(project, "lib/a.ex"), "defmodule ReadyGraph.A do\nend\n")

      store = Process.whereis(Giulia.Knowledge.Store)
      # While suspended, the Store cannot publish the graph.
      :sys.suspend(store)

      try do
        :ok = Indexer.scan(project, force: true)
        wait_for_compile(project, "skipped")
        Process.sleep(300)

        assert %{status: :building} = Indexer.status(project)
        assert %{vertices: 0} = Giulia.Knowledge.Store.stats(project)
      after
        :sys.resume(store)
      end

      wait_for_status(project, :idle, 3_000)
      assert %{vertices: vertices} = Giulia.Knowledge.Store.stats(project)
      assert vertices > 0
    end
  end

  describe "per-project compile folders" do
    setup do
      project =
        Path.join(System.tmp_dir!(), "giulia_folders_#{System.unique_integer([:positive])}")

      File.mkdir_p!(Path.join(project, "lib"))

      on_exit(fn ->
        File.rm_rf!(project)
        File.rm_rf!(Indexer.giulia_build_path(project))
        File.rm_rf!(Indexer.giulia_deps_path(project))
      end)

      %{project: project}
    end

    # Protects: every Mix subprocess of a scan (deps.get and compile) works
    # in the scanned project's own deps and build folders, never in the
    # daemon's (inherited MIX_DEPS_PATH / MIX_BUILD_PATH) or another
    # project's, where projects overwrite each other's dependency versions.
    test "deps.get and compile both run with the project's own folders", %{project: project} do
      log = Path.join(project, "mix_env.log")

      # Each Mix invocation calls project/0: record the env it sees.
      File.write!(Path.join(project, "mix.exs"), """
      defmodule CompileFolders.MixProject do
        use Mix.Project

        def project do
          File.write!(
            #{inspect(log)},
            Enum.map_join(~w(MIX_ENV MIX_BUILD_PATH MIX_DEPS_PATH), "|", &System.get_env/1) <> "\\n",
            [:append]
          )

          [app: :compile_folders_fixture, version: "0.1.0"]
        end
      end
      """)

      File.write!(Path.join(project, "lib/a.ex"), "defmodule CompileFolders.A do\nend\n")

      :ok = Indexer.scan(project, force: true)
      wait_for_compile(project, "ok")

      expected =
        Enum.join(
          ["test", Indexer.giulia_build_path(project), Indexer.giulia_deps_path(project)],
          "|"
        )

      lines = log |> File.read!() |> String.split("\n", trim: true)
      # One line from deps.get, at least one from compile.
      assert length(lines) >= 2
      assert Enum.uniq(lines) == [expected]
    end

    # Protects: two projects never share a deps or build folder.
    test "different projects get different folders" do
      a = "/projects/folder_a"
      b = "/projects/folder_b"

      refute Indexer.giulia_build_path(a) == Indexer.giulia_build_path(b)
      refute Indexer.giulia_deps_path(a) == Indexer.giulia_deps_path(b)
      refute Indexer.giulia_deps_path(a) == Indexer.giulia_build_path(a)
    end

    # Protects: `mix deps.get` clears the build marks of what it fetches in
    # every folder beside its build folder, so a build folder beside another
    # project's breaks a compile running there.
    test "the build folders of different projects are not beside each other" do
      parents =
        for project <- ["/projects/folder_a", "/projects/folder_b"], env <- ["test", "dev"] do
          {project, Path.dirname(Indexer.giulia_build_path(project, env))}
        end

      assert [{_, a}, {_, b}] = Enum.uniq(parents)
      refute a == b
    end

    # Protects: worker and monitor share the build volume and compile the
    # same project at the same moment; each role needs its own folders.
    test "worker and monitor get different folders for the same project" do
      # GIULIA_ROLE is global: restore it at once, not at test exit, so
      # background work of earlier tests sees the real role.
      previous = System.get_env("GIULIA_ROLE")

      paths = fn role ->
        System.put_env("GIULIA_ROLE", role)
        {Indexer.giulia_build_path("/projects/x"), Indexer.giulia_deps_path("/projects/x")}
      end

      {{worker_build, worker_deps}, {monitor_build, monitor_deps}} =
        try do
          {paths.("worker"), paths.("monitor")}
        after
          if previous,
            do: System.put_env("GIULIA_ROLE", previous),
            else: System.delete_env("GIULIA_ROLE")
        end

      refute worker_build == monitor_build
      refute worker_deps == monitor_deps
    end
  end

  defp write_mix_project(project) do
    File.write!(Path.join(project, "mix.exs"), """
    defmodule CompileOutcome.MixProject do
      use Mix.Project
      def project, do: [app: :compile_outcome_fixture, version: "0.1.0"]
    end
    """)
  end

  # A compile spawns `mix deps.get` and `mix compile`: allow up to 60 s.
  defp wait_for_compile(project, wanted, attempts \\ 300) do
    compile = Indexer.status(project).compile

    cond do
      compile.status == wanted ->
        compile

      attempts > 0 ->
        Process.sleep(200)
        wait_for_compile(project, wanted, attempts - 1)

      true ->
        flunk("expected compile status #{inspect(wanted)}, still #{inspect(compile)}")
    end
  end

  # Casts a forced scan and returns the pid(s) of the task(s) it started.
  # status/1 is a call from this same process, so it is handled after the
  # cast: once it returns, the task has been started.
  defp start_blocked_scan(project) do
    before = MapSet.new(Task.Supervisor.children(Giulia.TaskSupervisor))
    :ok = Indexer.scan(project, force: true)
    assert %{status: :scanning} = Indexer.status(project)

    Giulia.TaskSupervisor
    |> Task.Supervisor.children()
    |> Enum.reject(&MapSet.member?(before, &1))
  end

  defp wait_for_status(project, wanted, attempts \\ 50) do
    status = Indexer.status(project)

    cond do
      status.status == wanted ->
        status

      attempts > 0 ->
        Process.sleep(20)
        wait_for_status(project, wanted, attempts - 1)

      true ->
        flunk("expected status #{inspect(wanted)}, still #{inspect(status)}")
    end
  end

  describe "valid_project_root?/1 + project_markers/0" do
    # These are the hooks `/api/index/scan` uses to reject bad paths
    # with a 422 before dispatching a cast the Indexer would silently
    # refuse. Pin the contract so the HTTP layer stays in sync.
    test "project_markers/0 returns the canonical marker list" do
      markers = Indexer.project_markers()
      assert is_list(markers)
      assert "mix.exs" in markers
      assert "GIULIA.md" in markers
      assert "package.json" in markers
      assert "Cargo.toml" in markers
      assert "go.mod" in markers
    end

    test "valid_project_root?/1 returns false for nil, non-binary, and missing paths" do
      refute Indexer.valid_project_root?(nil)
      refute Indexer.valid_project_root?(:not_a_path)
      refute Indexer.valid_project_root?(42)
      refute Indexer.valid_project_root?("/definitely/does/not/exist/#{System.unique_integer([:positive])}")
    end

    test "valid_project_root?/1 returns true when a project marker exists" do
      tmp = Path.join(System.tmp_dir!(), "giulia_valid_root_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp)
      File.write!(Path.join(tmp, "mix.exs"), "# marker")

      try do
        assert Indexer.valid_project_root?(tmp)
      after
        File.rm_rf!(tmp)
      end
    end

    test "valid_project_root?/1 returns false for a directory without any marker" do
      tmp = Path.join(System.tmp_dir!(), "giulia_no_marker_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp)

      try do
        refute Indexer.valid_project_root?(tmp)
      after
        File.rm_rf!(tmp)
      end
    end
  end

  describe "ignored_dirs/0" do
    test "returns a list of directory names" do
      dirs = Indexer.ignored_dirs()
      assert is_list(dirs)
      assert "node_modules" in dirs
      assert "_build" in dirs
      assert "deps" in dirs
      assert ".git" in dirs
    end
  end

  describe "ignored?/1 — drop-side accountability" do
    # Parametric: every entry in @ignore_dirs must drop a path that lives
    # under it. The existing test hard-coded 4 dirs and missed silent
    # drift if someone added a new entry without updating the test; this
    # version iterates the live list so coverage stays in sync with
    # additions.
    for dir <- Giulia.Context.Indexer.ignored_dirs() do
      @tag dir: dir
      test "drops paths inside ignored dir #{inspect(dir)}", %{dir: dir} do
        assert Indexer.ignored?("/project/#{dir}/foo.ex"),
               "dir #{inspect(dir)} is in @ignore_dirs but ignored?/1 did not drop a path inside it"
      end
    end

    # Parametric over the sample of ignored file-extension patterns from
    # @ignore_patterns. We anchor on real canonical filenames rather than
    # introspecting the regex list (which would require exposing it).
    @pattern_fixtures [
      "module.beam",
      "code.pyc",
      "Foo.class",
      "native.o",
      "native.so",
      "plugin.dll",
      "app.min.js",
      "bundle.js.map",
      "mix.lock",
      "yarn.lock",
      "package-lock.json"
    ]
    for fixture <- @pattern_fixtures do
      @tag fixture: fixture
      test "drops file matching pattern fixture #{inspect(fixture)}", %{fixture: fixture} do
        assert Indexer.ignored?(fixture),
               "fixture #{inspect(fixture)} should match an @ignore_patterns regex"
      end
    end
  end

  describe "ignored?/1 — pass-through accountability" do
    # Counterpart to the drop-side tests: a diverse set of paths that
    # MUST survive the filter. Historically this was three hand-picked
    # cases; if someone adds an overzealous ignore entry that catches
    # real source files, the filter silently loses them. The pass-
    # through list is the half that catches that regression.
    @pass_through_fixtures [
      "/project/lib/my_module.ex",
      "/project/lib/deep/nested/module.ex",
      "/project/lib/my_app/server.ex",
      "/project/test/my_test.exs",
      "/project/test/giulia/knowledge/builder_test.exs",
      "/project/config/runtime.exs",
      "/project/mix.exs",
      "/project/priv/repo/migrations/20250101_create_users.exs",
      # File named like an ignored suffix but not actually matching
      "/project/lib/beam_counter.ex",
      "/project/lib/pyc_detector.ex",
      "/project/lib/json/parser.ex",
      # Project root with a hyphen in the name (edge case)
      "/some-monorepo/apps/my_app/lib/my_app.ex",
      # Single-letter names
      "/project/lib/a.ex",
      "/project/test/b.exs"
    ]
    for fixture <- @pass_through_fixtures do
      @tag fixture: fixture
      test "passes through #{inspect(fixture)}", %{fixture: fixture} do
        refute Indexer.ignored?(fixture),
               "#{inspect(fixture)} should survive the filter; something in the ignore lists is over-matching"
      end
    end

    test "pass-through sample is larger than drop fixtures" do
      # Sanity check: if someone removes pass-through fixtures while
      # growing the drop fixtures, the N-K balance the dialogue argued
      # for degrades. Keep the asymmetry documented.
      assert length(@pass_through_fixtures) >= length(@pattern_fixtures)
    end
  end

  describe "scan/1" do
    test "is a cast that returns :ok" do
      # scan is async (cast), should not crash even with bad path
      assert :ok = Indexer.scan("/nonexistent/path")
    end
  end

  describe "index_path/1" do
    test "is an alias for scan/1" do
      assert :ok = Indexer.index_path("/nonexistent/path")
    end
  end

  describe "scan_file/1" do
    test "is a cast that returns :ok" do
      assert :ok = Indexer.scan_file("/nonexistent/file.ex")
    end
  end

  describe "index_file/1" do
    test "is an alias for scan_file/1" do
      assert :ok = Indexer.index_file("/nonexistent/file.ex")
    end
  end
end
