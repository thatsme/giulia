Code.require_file("../../support/audited_project.exs", __DIR__)

defmodule Giulia.Advisories.UsageTest do
  @moduledoc """
  The modules said to use a package are those the compiler saw using it, and
  nothing is said from a compile that no longer matches the project.
  """
  use ExUnit.Case, async: false

  import Giulia.Test.AuditedProject, only: [write_mix: 2, write_lock: 2]
  import Giulia.Test.OsvDump

  alias Giulia.Advisories
  alias Giulia.Context.Indexer

  @moduletag capture_log: true
  @moduletag timeout: 180_000

  # name => modules of the package
  @packages %{
    "plug" => ["Plug.Conn"],
    "plug_cowboy" => ["Plug.Cowboy"],
    "bandit" => ["Bandit"],
    "unused" => ["Unused"],
    "mox_like" => ["MoxLike"]
  }
  @apps Map.keys(@packages) ++ ["gen_cycle", "dev_only"]

  setup_all do
    root = Path.join(System.tmp_dir!(), "giulia_usage_#{System.unique_integer([:positive])}")
    dir = Path.join(root, "project")

    for {app, [module]} <- @packages do
      folder = Path.join([dir, "vendor", app])
      write(folder, "lib/#{app}.ex", "defmodule #{module} do\n  def run(x), do: x\nend\n")

      write(folder, "mix.exs", """
      defmodule #{Macro.camelize(app)}.MixProject do
        use Mix.Project
        def project, do: [app: :#{app}, version: "1.0.0"]
      end
      """)
    end

    write(Path.join(dir, "vendor/gen_cycle"), "src/gen_cycle.erl", """
    -module(gen_cycle).
    -callback init(term()) -> term().
    """)

    write(Path.join(dir, "vendor/gen_cycle"), "mix.exs", """
    defmodule GenCycle.MixProject do
      use Mix.Project
      def project, do: [app: :gen_cycle, version: "1.0.0"]
    end
    """)

    write(dir, "lib/cycle.ex", """
    defmodule Audited.Cycle do
      @behaviour :gen_cycle
      def init(x), do: x
    end
    """)

    # Runs code and defines no module, as a file with only Mox.defmock/2 does.
    write(dir, "lib/setup.ex", "MoxLike.run(1)\n")

    deps = Enum.map_join(@apps -- ["dev_only"], ", ", &~s|{:#{&1}, path: "vendor/#{&1}"}|)
    write_mix(dir, "[#{deps}]")
    write_lock(dir, lock("1.0.0"))
    write(dir, "GIULIA.md", "# fixture\n")
    write(dir, "config/config.exs", "import Config\nconfig :audited, adapter: Bandit\n")

    write(dir, "lib/web.ex", """
    defmodule Audited.Web do
      alias Plug.Conn

      def call(conn), do: Conn.run(conn)
    end
    """)

    write(dir, "lib/server.ex", """
    defmodule Audited.Server do
      def start, do: Plug.Cowboy.run([])
    end
    """)

    write(dir, "lib/templates/page.eex", "a\n<%= MoxLike.run(1) %>\n")
    write(dir, "lib/words.txt", "word\n")

    write(dir, "lib/page.ex", """
    defmodule Audited.Page do
      require EEx
      @external_resource Path.join(__DIR__, "words.txt")
      @external_resource Path.join(__DIR__, "templates/page.eex")
      EEx.function_from_file(:def, :page, Path.join(__DIR__, "templates/page.eex"), [])
    end
    """)

    write(dir, "lib/plain.ex", "defmodule Audited.Plain do\nend\n")
    # Compiled, and leaves no module.
    write(dir, "lib/comment.ex", "# nothing\n")
    # In a folder that is scanned and not compiled.
    write(
      dir,
      "test/fixtures/left_out.ex",
      "defmodule LeftOut do\n  def f, do: Unused.run(1)\nend\n"
    )

    assert scan(dir) == "ok"

    on_exit(fn ->
      wait_until(fn -> Indexer.forget(dir) == :ok end)
      Giulia.Persistence.Writer.flush_now(dir)
      Giulia.Persistence.Store.close(dir)
      File.rm_rf!(root)
      File.rm_rf!(Path.dirname(Indexer.giulia_build_path(dir)))
    end)

    %{dir: dir}
  end

  defp write(dir, file, text) do
    path = Path.join(dir, file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp lock(version) do
    entries = Enum.map(@apps, &~s|"#{&1}": {:hex, :#{&1}, "#{version}", "aa", [:mix], []}|)
    "%{" <> Enum.join(entries, ", ") <> "}"
  end

  defp wait_until(fun, attempts \\ 3000) do
    cond do
      fun.() -> :ok
      attempts > 0 -> Process.sleep(20) && wait_until(fun, attempts - 1)
      true -> flunk("condition never met")
    end
  end

  # Change a file for one test only.
  defp change(dir, file, text) do
    path = Path.join(dir, file)
    before = File.read(path)

    on_exit(fn ->
      case before do
        {:ok, content} -> File.write!(path, content)
        {:error, :enoent} -> File.rm!(path)
      end
    end)

    if text, do: File.write!(path, text), else: File.rm!(path)
  end

  defp scan(dir) do
    :scanning = Indexer.request_scan(dir, force: true)
    wait_until(fn -> match?(%{status: :idle, file_count: n} when n > 0, Indexer.status(dir)) end)
    Indexer.status(dir).compile.status
  end

  defp audit(dir) do
    records = Enum.map(@apps, &record("EEF-" <> &1, &1, [%{"introduced" => "0"}]))

    database = %{
      index: index(records),
      records: length(records),
      checked_at: DateTime.utc_now(),
      dump_date: nil,
      accepted: nil,
      failure: nil
    }

    audit = Advisories.audit(dir, {:ok, database})
    assert length(audit.vulnerabilities) == length(@apps)
    Map.new(audit.vulnerabilities, &{&1.app, &1})
  end

  defp used_by(dir), do: Map.new(audit(dir), fn {app, finding} -> {app, finding.used_by} end)

  test "a reference belongs to the package that has the module, not to a prefix", %{dir: dir} do
    used = used_by(dir)
    assert %{status: "references_found", stale_files: []} = used["plug"]

    assert used["plug"].modules == [
             %{module: "Audited.Web", file: "lib/web.ex", lines: [2, 4], note: nil, templates: []}
           ]

    assert used["plug_cowboy"].modules ==
             [
               %{
                 module: "Audited.Server",
                 file: "lib/server.ex",
                 lines: [2],
                 note: nil,
                 templates: []
               }
             ]
  end

  test "a behaviour that is an Erlang module is a reference", %{dir: dir} do
    assert %{status: "references_found", modules: [found]} = used_by(dir)["gen_cycle"]

    assert found == %{
             module: "Audited.Cycle",
             file: "lib/cycle.ex",
             lines: nil,
             note: "behaviour",
             templates: []
           }
  end

  test "a file without a module has references too, also when it did not change", %{dir: dir} do
    found = %{module: nil, file: "lib/setup.ex", lines: [1], note: nil, templates: []}
    assert found in used_by(dir)["mox_like"].modules

    on_exit(fn -> assert scan(dir) == "ok" end)
    change(dir, "lib/plain.ex", "defmodule Audited.Plain do\n  def f, do: 1\nend\n")
    assert scan(dir) == "ok"
    assert %{modules: modules, stale_files: []} = used_by(dir)["mox_like"]
    assert found in modules
  end

  test "a package named only in the configuration is direct, without a reference", %{dir: dir} do
    assert %{used_by: used_by, required_by: required_by} = audit(dir)["bandit"]
    assert %{status: "no_static_reference_found", modules: [], detail: detail} = used_by
    assert detail =~ "configuration"
    # The fixture is outside the compile paths: counted, and not stale.
    assert detail =~ "1 source files outside the compile paths"
    assert %{status: "found", direct: true} = required_by
  end

  test "a new fixture is counted, a new file in lib is stale", %{dir: dir} do
    change(dir, "test/fixtures/new.ex", "defmodule NewFixture do\nend\n")
    assert %{status: "no_static_reference_found", stale_files: []} = used = used_by(dir)["unused"]
    assert used.detail =~ "2 source files outside the compile paths"

    change(dir, "lib/new.ex", "defmodule Audited.New do\nend\n")
    stale = [%{file: "lib/new.ex", reason: "new"}]

    assert %{status: "unknown", reason: "stale_files", stale_files: ^stale} =
             used_by(dir)["unused"]
  end

  # Protects: a template is code of the project, so an audit made after an edit
  # does not answer from the compile before it.
  test "an edited, new or deleted template is stale at once", %{dir: dir} do
    # Runs last, when the template is as it was.
    on_exit(fn -> scan(dir) end)
    template = "lib/templates/page.eex"
    used = used_by(dir)
    assert %{status: "no_static_reference_found", stale_files: []} = used["unused"]
    assert [page] = Enum.filter(used["mox_like"].modules, &(&1.file == "lib/page.ex"))
    assert page.lines == [5]
    assert page.templates == [%{file: template, line: 2}]

    change(dir, template, "<%= Unused.run(1) %>\n")
    stale = [%{file: template, reason: "changed"}]
    used = used_by(dir)
    assert %{status: "unknown", reason: "stale_files", stale_files: ^stale} = used["unused"]
    refute Enum.any?(used["mox_like"].modules, &(&1.file == "lib/page.ex"))

    change(dir, template, nil)
    assert %{status: "unknown", stale_files: [%{reason: "deleted"}]} = used_by(dir)["unused"]

    change(dir, template, "<%= Unused.run(1) %>\n")
    assert scan(dir) == "ok"

    assert %{status: "references_found", modules: [page], stale_files: []} =
             used_by(dir)["unused"]

    assert page.templates == [%{file: template, line: 1}]
  end

  test "a template added beside the compiled ones is new", %{dir: dir} do
    change(dir, "lib/templates/more.eex", "<%= Unused.run(1) %>\n")
    stale = [%{file: "lib/templates/more.eex", reason: "new"}]
    assert %{status: "unknown", stale_files: ^stale} = used_by(dir)["unused"]
  end

  test "another file that a module declares as its resource is stale when edited", %{dir: dir} do
    change(dir, "lib/words.txt", "other\n")
    stale = [%{file: "lib/words.txt", reason: "changed"}]
    assert %{status: "unknown", stale_files: ^stale} = used_by(dir)["unused"]
  end

  test "another mix.exs may compile other paths", %{dir: dir} do
    change(dir, "mix.exs", File.read!(Path.join(dir, "mix.exs")) <> "# edited\n")
    assert %{status: "unknown", stale_files: [stale]} = used_by(dir)["unused"]
    assert stale == %{file: "mix.exs", reason: "changed"}
  end

  test "a package that is not in the build is unknown", %{dir: dir} do
    assert %{status: "unknown", reason: "not_built"} = used_by(dir)["dev_only"]
  end

  test "a changed file loses its references, those of the others stay", %{dir: dir} do
    change(
      dir,
      "lib/server.ex",
      "defmodule Audited.Server do\n  def start, do: Unused.run(1)\nend\n"
    )

    used = used_by(dir)
    stale = [%{file: "lib/server.ex", reason: "changed"}]

    assert %{status: "references_found", stale_files: ^stale, modules: [_]} = used["plug"]

    for app <- ["plug_cowboy", "unused", "bandit"] do
      assert %{status: "unknown", reason: "stale_files", stale_files: ^stale} = used[app]
    end
  end

  test "new and deleted files are stale too", %{dir: dir} do
    change(dir, "lib/new.ex", "defmodule Audited.New do\n  def f, do: Unused.run(1)\nend\n")
    change(dir, "lib/plain.ex", nil)

    assert %{status: "unknown", reason: "stale_files", stale_files: stale} =
             used_by(dir)["unused"]

    assert stale == [
             %{file: "lib/new.ex", reason: "new"},
             %{file: "lib/plain.ex", reason: "deleted"}
           ]
  end

  # No cached check may answer for the time before the edit.
  test "an edit counts in the audit that follows at once", %{dir: dir} do
    assert %{status: "no_static_reference_found"} = used_by(dir)["unused"]
    # The report of the index is cached now, and says that nothing changed.
    assert %{stale: 0} = Giulia.Context.Freshness.report(dir)

    change(dir, "lib/plain.ex", "defmodule Audited.Plain do\n  def f, do: Unused.run(1)\nend\n")

    assert %{status: "unknown", reason: "stale_files", stale_files: stale} =
             used_by(dir)["unused"]

    assert stale == [%{file: "lib/plain.ex", reason: "changed"}]
  end

  # The index is newer than the compile then: only the records tell.
  test "a file scanned again after an edit is stale while the compile fails", %{dir: dir} do
    # Registered first, so it runs when the files are as before.
    on_exit(fn -> assert scan(dir) == "ok" end)

    change(
      dir,
      "lib/server.ex",
      "defmodule Audited.Server do\n  def start, do: Unused.run(1)\nend\n"
    )

    change(dir, "lib/plain.ex", "defmodule Audited.Plain do\n  raise \"broken\"\nend\n")

    assert scan(dir) == "failed"
    assert %{stale: 0} = Giulia.Context.Freshness.report(dir)

    used = used_by(dir)

    stale = [
      %{file: "lib/plain.ex", reason: "changed"},
      %{file: "lib/server.ex", reason: "changed"}
    ]

    assert %{status: "unknown", reason: "stale_files", stale_files: ^stale} = used["unused"]
    assert used["unused"].detail =~ ~r/the last compile .* failed with exit code 1; .*broken/
    assert %{status: "references_found", stale_files: ^stale} = used["plug"]
  end

  test "with another lock file nothing of the compile is used", %{dir: dir} do
    change(dir, "mix.lock", lock("1.0.1"))

    assert dir |> used_by() |> Map.values() |> Enum.map(& &1.reason) |> Enum.uniq() == [
             "changed_lock"
           ]
  end

  test "a project that no scan compiled is unknown", %{dir: dir} do
    other = Path.join(dir, "vendor/plug")
    change(dir, "vendor/plug/mix.lock", lock("1.0.0"))
    assert %{"plug" => %{status: "unknown", reason: "no_records"}} = used_by(other)
  end

  describe "without a scan" do
    setup do
      root = Path.join(System.tmp_dir!(), "giulia_usage_#{System.unique_integer([:positive])}")
      build = Indexer.giulia_build_path(root)

      on_exit(fn ->
        File.rm_rf!(root)
        File.rm_rf!(Path.dirname(build))
      end)

      %{root: root, build: build}
    end

    defp compile(%{root: root, build: build}) do
      env = [{"MIX_ENV", "test"}, {"MIX_BUILD_PATH", build}, {"MIX_DEPS_PATH", build <> "_deps"}]
      {_output, exit_code} = Giulia.Compiled.Records.mix_compile(root, build, env)
      exit_code
    end

    defp mix_exs(name, config) do
      """
      defmodule #{name}.MixProject do
        use Mix.Project
        def project, do: [version: "0.1.0", #{config}]
        defp elixirc_paths(:test), do: ["lib", "extra"]
        defp elixirc_paths(:dev), do: ["lib", "dev"]
      end
      """
    end

    defp stale(root) do
      {:ok, compiled} = Giulia.Advisories.Usage.compiled(root)
      {Enum.map(compiled.stale_files, &{&1.file, &1.reason}), compiled.outside}
    end

    test "the compile paths are those of each umbrella application", %{root: root} = ctx do
      write(root, "mix.exs", mix_exs("Umbrella", ~s|apps_path: "apps"|))
      own = mix_exs("One", "app: :one, elixirc_paths: elixirc_paths(Mix.env())")
      write(root, "apps/one/mix.exs", own)

      write(
        root,
        "apps/two/mix.exs",
        "defmodule Two.MixProject do\n  use Mix.Project\n  def project, do: [app: :two, version: \"0.1.0\"]\nend\n"
      )

      for app <- ["one", "two"],
          do:
            write(root, "apps/#{app}/lib/#{app}.ex", "defmodule #{Macro.camelize(app)} do\nend\n")

      assert compile(ctx) == 0
      assert stale(root) == {[], 0}

      for app <- ["one", "two"],
          do: write(root, "apps/#{app}/extra/x.ex", "defmodule X do\nend\n")

      # Compiled for :dev alone, so that no record can tell.
      write(root, "apps/one/dev/tool.ex", "defmodule Tool do\nend\n")

      assert {[{"apps/one/dev/tool.ex", "not_compiled"}, {"apps/one/extra/x.ex", "new"}], _} =
               stale(root)

      # An application added since.
      write(root, "apps/three/mix.exs", "")
      write(root, "apps/three/lib/three.ex", "defmodule Three do\nend\n")
      assert {"apps/three/lib/three.ex", "new"} in elem(stale(root), 0)
    end

    test "other paths in mix.exs count after the next compile", %{root: root} = ctx do
      write(root, "mix.exs", mix_exs("One", "app: :one"))
      write(root, "lib/one.ex", "defmodule One do\nend\n")
      write(root, "extra/x.ex", "defmodule X do\nend\n")
      assert compile(ctx) == 0
      assert {[], _} = stale(root)

      write(root, "mix.exs", mix_exs("One", "app: :one, elixirc_paths: elixirc_paths(Mix.env())"))
      assert {[{"mix.exs", "changed"}], _} = stale(root)
      assert compile(ctx) == 0
      assert {[], _} = stale(root)
      write(root, "extra/y.ex", "defmodule Y do\nend\n")
      assert {[{"extra/y.ex", "new"}], _} = stale(root)
    end

    test "says why a project does not compile, until it does", %{root: root} = ctx do
      write(root, "mix.exs", mix_exs("One", "app: :one"))
      write(root, "lib/one.ex", "defmodule One do\n  raise \"broken\"\nend\n")
      write(root, ".tool-versions", "elixir 99.1.0-otp-28\n")
      assert {:unknown, "no_records", _} = Giulia.Advisories.Usage.compiled(root)

      assert compile(ctx) == 1
      assert {:unknown, "compile_failed", detail} = Giulia.Advisories.Usage.compiled(root)
      assert detail =~ "99.1.0"
      assert detail =~ System.version()
      assert detail =~ "broken"

      write(root, "lib/one.ex", "defmodule One do\nend\n")
      assert compile(ctx) == 0
      assert {:ok, %{failure: nil}} = Giulia.Advisories.Usage.compiled(root)
    end
  end
end
