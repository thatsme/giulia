defmodule Giulia.Knowledge.UnusedVariantsTest do
  @moduledoc """
  `dead_code` with `group_by=mfa` lists the functions defined at several
  arities where only some arities are called: generalizations nobody uses.
  """
  use ExUnit.Case, async: false

  alias Giulia.AST.Analysis
  alias Giulia.Context.Store, as: ContextStore
  alias Giulia.Knowledge.{Metrics, Store}

  defp entry(name, arity, used?), do: %{module: "M", name: name, arity: arity, used?: used?}

  describe "unused_variants/1" do
    test "a function with used and unused arities is listed" do
      entries = [entry("f", 1, false), entry("f", 2, true), entry("f", 3, false)]

      assert [%{module: "M", function: "f", arities: [1, 2, 3], called_arities: [2]}] =
               Metrics.unused_variants(entries)
    end

    test "all arities unused or all used, or a single arity, is not listed" do
      entries = [
        entry("f", 1, false),
        entry("f", 2, false),
        entry("g", 1, true),
        entry("g", 2, true),
        entry("h", 1, false)
      ]

      assert Metrics.unused_variants(entries) == []
    end

    # Several clauses of one definition are one arity: used if any is.
    test "clauses of one arity count once; modules are separate" do
      entries = [
        entry("f", 1, true),
        entry("f", 1, false),
        entry("f", 2, false),
        %{module: "N", name: "f", arity: 2, used?: true}
      ]

      assert [%{module: "M", arities: [1, 2], called_arities: [1]}] =
               Metrics.unused_variants(entries)
    end

    test "empty input lists nothing" do
      assert Metrics.unused_variants([]) == []
    end
  end

  describe "call collection" do
    # Protects: the call on the right of `|>` has the piped value as its
    # first argument, with or without parentheses, in nested pipes too.
    test "piped calls are recorded with their full arity", %{} do
      dir = Path.join(System.tmp_dir!(), "giulia_pipe_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      path = Path.join(dir, "p.ex")

      File.write!(path, """
      defmodule P do
        def run(x), do: x |> Mod.a(1) |> Mod.b() |> local_c
        def local_c(y), do: y
      end
      """)

      calls = Metrics.collect_all_calls(%{path => %{modules: [%{name: "P"}], imports: []}})

      assert {"Mod", "a", 2} in calls
      assert {"Mod", "b", 1} in calls
      assert Enum.any?(calls, &match?({_, :local, "local_c", 1}, &1))
    end
  end

  describe "dead_code with group_by" do
    # Dead-code analysis reads each file to collect its calls: the fixture
    # files exist on disk.
    setup do
      project =
        Path.join(
          System.tmp_dir!(),
          "giulia_unused_variants_#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(Path.join(project, "lib/uv"))

      on_exit(fn ->
        ContextStore.clear_asts(project)
        File.rm_rf!(project)
      end)

      source = """
      defmodule Uv.Lib do
        def fetch(id), do: fetch(id, [])
        def fetch(id, opts), do: {id, opts}
        def fetch(id, opts, _extra), do: {id, opts}
        def get(id, opts \\\\ []), do: {id, opts}
        def get(id, opts, _extra), do: {id, opts}
        def put(id, opts), do: {id, opts}
        def put(id, opts, _extra), do: {id, opts}
      end
      """

      caller = """
      defmodule Uv.Caller do
        def run, do: {Uv.Lib.fetch(1), Uv.Lib.get(1), 1 |> Uv.Lib.put([])}
      end
      """

      for {name, src} <- [{"lib/uv/lib.ex", source}, {"lib/uv/caller.ex", caller}] do
        path = Path.join(project, name)
        File.write!(path, src)
        {:ok, ast} = Sourceror.parse_string(src)
        ContextStore.put_ast(project, path, Analysis.analyze(ast, src))
      end

      :ok = Store.rebuild(project, ContextStore.all_asts(project))
      %{project: project}
    end

    # Protects: the variant computed from the real dead-code analysis.
    test "an arity no one calls is reported next to the called ones", %{project: project} do
      {:ok, result} = Store.find_dead_code(project, group_by: "mfa")

      assert %{module: "Uv.Lib", function: "fetch", arities: [1, 2, 3], called_arities: [1, 2]} in result.unused_variants
    end

    # Protects the default-argument range: get(1) reaches get/2 (opts has a
    # default), so get/2 is used and only get/3 is unused.
    test "a call within a definition's default-argument range uses it", %{project: project} do
      {:ok, result} = Store.find_dead_code(project, group_by: "mfa")

      assert %{module: "Uv.Lib", function: "get", arities: [2, 3], called_arities: [2]} in result.unused_variants
    end

    # Protects the pipe arity: `1 |> put([])` calls put/2, not put/1.
    test "a piped call reaches the arity including the piped value", %{project: project} do
      {:ok, result} = Store.find_dead_code(project, group_by: "mfa")

      assert %{module: "Uv.Lib", function: "put", arities: [2, 3], called_arities: [2]} in result.unused_variants
    end

    test "without group_by the response is unchanged", %{project: project} do
      {:ok, with_option} = Store.find_dead_code(project, group_by: nil)
      refute Map.has_key?(with_option, :unused_variants)

      {:ok, plain} = Store.find_dead_code(project)
      assert Map.delete(with_option, :relevance) == Map.delete(plain, :relevance)
    end

    test "the MCP tool passes group_by through", %{project: project} do
      {:ok, result} =
        Giulia.MCP.Dispatch.Knowledge.dead_code(%{"path" => project, "group_by" => "mfa"})

      assert Enum.any?(result.unused_variants, &(&1.function == "fetch"))
    end
  end
end
