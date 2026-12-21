defmodule Giulia.Enrichment.WriterReaderTest do
  use ExUnit.Case, async: false

  alias Giulia.Enrichment.{Reader, Registry, Writer}
  alias Giulia.Persistence.Store

  setup do
    project =
      Path.join(
        System.tmp_dir!(),
        "giulia_enrichment_rw_#{:erlang.unique_integer([:positive])}"
      )

    File.mkdir_p!(project)
    {:ok, _db} = Store.open(project)
    Registry.reload()

    on_exit(fn ->
      Store.close(project)
      File.rm_rf!(project)
    end)

    %{project: project}
  end

  defp finding(opts) do
    Map.merge(
      %{
        scope: :function,
        module: "Foo",
        function: "bar",
        arity: 1,
        severity: :warning,
        check: "Credo.Check.X",
        message: "msg",
        line: 10
      },
      Enum.into(opts, %{})
    )
  end

  describe "fetch_for_mfa/2 — never-ingested vs no-findings" do
    test "returns empty map %{} when no tool has been ingested", %{project: project} do
      assert Reader.fetch_for_mfa(project, "Foo.bar/1") == %{}
    end

    test "returns %{tool: []} after ingest with no findings on that MFA",
         %{project: project} do
      {:ok, _} = Writer.replace_for(:credo, project, [finding(module: "Other")])
      result = Reader.fetch_for_mfa(project, "Foo.bar/1")
      assert result == %{credo: []}
    end

    test "returns %{tool: [findings]} after ingest with matching MFA", %{project: project} do
      {:ok, _} = Writer.replace_for(:credo, project, [finding([])])
      result = Reader.fetch_for_mfa(project, "Foo.bar/1")
      assert [%{module: "Foo", function: "bar", arity: 1}] = result[:credo]
    end
  end

  describe "fetch_for_module/2" do
    test "returns module-scoped findings under the module key", %{project: project} do
      {:ok, _} =
        Writer.replace_for(:credo, project, [
          %{
            scope: :module,
            module: "Foo",
            severity: :warning,
            check: "X",
            message: "module-level",
            line: 1
          }
        ])

      result = Reader.fetch_for_module(project, "Foo")
      assert [%{message: "module-level"}] = result[:credo]
    end
  end

  describe "tools_ingested/1" do
    test "returns empty list before any ingest", %{project: project} do
      assert Reader.tools_ingested(project) == []
    end

    test "returns the tool atom after ingest", %{project: project} do
      {:ok, _} = Writer.replace_for(:credo, project, [finding([])])
      assert Reader.tools_ingested(project) == [:credo]
    end
  end

  describe "replace_for/3 — replace-on-ingest semantics" do
    test "second ingest replaces (does not append) prior findings", %{project: project} do
      {:ok, _} = Writer.replace_for(:credo, project, [finding(message: "first")])
      {:ok, summary} = Writer.replace_for(:credo, project, [finding(message: "second")])

      assert summary.replaced == 1
      assert summary.targets == 1
      assert summary.findings == 1

      [f] = Reader.fetch_for_mfa(project, "Foo.bar/1")[:credo]
      assert f.message == "second"
    end

    test "ingest of empty list deletes all prior findings", %{project: project} do
      {:ok, _} = Writer.replace_for(:credo, project, [finding([])])
      {:ok, summary} = Writer.replace_for(:credo, project, [])

      assert summary.replaced == 1
      assert Reader.fetch_for_mfa(project, "Foo.bar/1") == %{credo: []}
    end
  end

  describe "provenance stamping" do
    test "every finding gets provenance with tool, run_at, source_digest_at_run",
         %{project: project} do
      {:ok, _} = Writer.replace_for(:credo, project, [finding([])])
      [f] = Reader.fetch_for_mfa(project, "Foo.bar/1")[:credo]

      assert f.provenance.tool == :credo
      assert %DateTime{} = f.provenance.run_at
      # source_digest_at_run is nil unless the finding had a :file pointing
      # to an actual file (this fixture doesn't set :file).
      assert Map.has_key?(f.provenance, :source_digest_at_run)
    end

    # Invariant: the digest is the MD5 of the finding's file (relative to the
    # project) as it was at ingest, so a later edit of the file is detectable.
    test "source_digest_at_run is the MD5 of the finding's project-relative file",
         %{project: project} do
      File.mkdir_p!(Path.join(project, "lib"))
      File.write!(Path.join(project, "lib/foo.ex"), "defmodule Foo do\nend\n")

      {:ok, _} = Writer.replace_for(:credo, project, [finding(file: "lib/foo.ex")])
      [f] = Reader.fetch_for_mfa(project, "Foo.bar/1")[:credo]

      expected = :erlang.md5("defmodule Foo do\nend\n") |> Base.encode16(case: :lower)
      assert f.provenance.source_digest_at_run == expected
    end

    test "source_digest_at_run is nil when the finding's file does not exist",
         %{project: project} do
      {:ok, _} = Writer.replace_for(:credo, project, [finding(file: "lib/missing.ex")])
      [f] = Reader.fetch_for_mfa(project, "Foo.bar/1")[:credo]

      assert f.provenance.source_digest_at_run == nil
    end

    # Invariant: the version comes from the analysed project's mix.lock (the
    # tool's own package), not from the daemon's working directory.
    test "tool_version is the tool's package version in the project's mix.lock",
         %{project: project} do
      File.write!(Path.join(project, "mix.lock"), """
      %{
        "excoveralls": {:hex, :excoveralls, "0.18.5", "abc", [:mix], [], "hexpm", "def"},
        "sobelow": {:hex, :sobelow, "0.14.1", "abc", [:mix], [], "hexpm", "def"},
      }
      """)

      {:ok, _} = Writer.replace_for(:sobelow, project, [finding([])])
      {:ok, _} = Writer.replace_for(:coverage, project, [finding([])])
      {:ok, _} = Writer.replace_for(:credo, project, [finding([])])
      found = Reader.fetch_for_mfa(project, "Foo.bar/1")

      assert [%{provenance: %{tool_version: "0.14.1"}}] = found[:sobelow]
      assert [%{provenance: %{tool_version: "0.18.5"}}] = found[:coverage]
      assert [%{provenance: %{tool_version: "unknown"}}] = found[:credo]
    end

    test "tool_version is unknown for a project without mix.lock", %{project: project} do
      {:ok, _} = Writer.replace_for(:credo, project, [finding([])])
      [f] = Reader.fetch_for_mfa(project, "Foo.bar/1")[:credo]

      assert f.provenance.tool_version == "unknown"
    end

    test "resolution_ambiguous defaults to false when not set by parser",
         %{project: project} do
      {:ok, _} = Writer.replace_for(:credo, project, [finding([])])
      [f] = Reader.fetch_for_mfa(project, "Foo.bar/1")[:credo]
      assert f.resolution_ambiguous == false
    end

    test "resolution_ambiguous is preserved when set by parser", %{project: project} do
      ambiguous_finding =
        finding([])
        |> Map.put(:scope, :module)
        |> Map.put(:resolution_ambiguous, true)
        |> Map.delete(:function)
        |> Map.delete(:arity)

      {:ok, _} = Writer.replace_for(:credo, project, [ambiguous_finding])
      [f] = Reader.fetch_for_module(project, "Foo")[:credo]
      assert f.resolution_ambiguous == true
    end
  end

  describe "ingests/1" do
    # Protects: the monitor shows which tools were ingested, when, and how
    # many findings each stored — an empty ingest included.
    test "one entry per ingested tool, with its time and count", %{project: project} do
      assert Reader.ingests(project) == []

      {:ok, _} =
        Writer.replace_for(:sobelow, project, [
          finding([]),
          finding(function: "baz"),
          finding(function: "qux", check: "SQL.Query")
        ])

      {:ok, _} = Writer.replace_for(:credo, project, [])

      assert [
               %{tool: :credo, findings: 0, run_at: %DateTime{}, by_check: %{}},
               %{
                 tool: :sobelow,
                 findings: 3,
                 run_at: %DateTime{},
                 by_check: %{"Credo.Check.X" => 2, "SQL.Query" => 1}
               }
             ] = Reader.ingests(project)
    end

    test "an ingest recorded before times were kept has no time or count", %{project: project} do
      {:ok, db} = Store.get_db(project)
      CubDB.put(db, {:enrichment, :dialyzer, project, :__ingested__}, true)

      assert [%{tool: :dialyzer, run_at: nil, findings: nil, by_check: %{}}] =
               Reader.ingests(project)
    end

    test "a path without a cache has no ingests" do
      assert Reader.ingests("/nonexistent/project/#{System.unique_integer([:positive])}") == []
    end
  end

  describe "fetch_for_module_and_functions/2" do
    # Protects: a module's view gathers its own findings and those of its
    # functions, not those of nested modules or modules sharing a prefix.
    test "the module and its own functions only", %{project: project} do
      {:ok, _} =
        Writer.replace_for(:credo, project, [
          finding(scope: :module, module: "Foo", function: nil, arity: nil, message: "own"),
          finding(function: "bar", arity: 1, message: "bar/1"),
          finding(function: "baz", arity: 0, message: "baz/0"),
          finding(module: "Foo.Inner", function: "x", arity: 0, message: "nested"),
          finding(module: "FooBar", function: "y", arity: 0, message: "prefix")
        ])

      assert %{credo: findings} = Reader.fetch_for_module_and_functions(project, "Foo")
      assert findings |> Enum.map(& &1.message) |> Enum.sort() == ["bar/1", "baz/0", "own"]
    end

    test "never ingested, and ingested with nothing on the module", %{project: project} do
      assert Reader.fetch_for_module_and_functions(project, "Foo") == %{}

      {:ok, _} = Writer.replace_for(:coverage, project, [finding(module: "Other")])
      assert Reader.fetch_for_module_and_functions(project, "Foo") == %{coverage: []}
      assert Reader.fetch_for_module_and_functions(project, "") == %{coverage: []}
    end
  end
end
