defmodule Giulia.Knowledge.LexicalScopeTest do
  @moduledoc """
  Call and reference edges resolve names through the lexical scope of the
  calling def, as the compiler does: `as:` aliases, per-module (not
  per-file) aliases, imports honouring only:/except:, function-local
  directives, and `use` credited to the module that contains it.
  """
  use ExUnit.Case, async: false

  alias Giulia.AST.Analysis
  alias Giulia.Context.Store, as: ContextStore
  alias Giulia.Knowledge.Store

  @moduletag :tmp_dir

  @util """
  defmodule Proj.Util do
    def helper(x), do: x
    def other(x), do: x
    def f, do: :ok
  end
  """

  setup %{tmp_dir: dir} do
    if Process.whereis(ContextStore) == nil, do: start_supervised!({ContextStore, []})
    if Process.whereis(Store) == nil, do: start_supervised!({Store, []})
    ContextStore.clear_asts(dir)
    on_exit(fn -> ContextStore.clear_asts(dir) end)
    :ok
  end

  defp build(dir, files) do
    Enum.each([{"util.ex", @util} | files], fn {name, source} ->
      path = Path.join(dir, name)
      File.write!(path, source)
      {:ok, ast} = Sourceror.parse_string(source)
      ContextStore.put_ast(dir, path, Analysis.analyze(ast, source))
    end)

    :ok = Store.rebuild(dir, ContextStore.all_asts(dir))
    Store.graph(dir)
  end

  defp labels(graph, from, to), do: graph |> Graph.edges(from, to) |> Enum.map(& &1.label)

  describe "aliases" do
    test "alias with as: resolves the chosen name", %{tmp_dir: dir} do
      g =
        build(dir, [
          {"a.ex",
           """
           defmodule Proj.A do
             alias Proj.Util, as: U
             def run, do: U.helper(1)
           end
           """}
        ])

      assert {:calls, :alias_resolved} in labels(g, "Proj.A.run/0", "Proj.Util.helper/1")
    end

    test "an alias in one module does not leak into a sibling module", %{tmp_dir: dir} do
      g =
        build(dir, [
          {"two.ex",
           """
           defmodule Proj.One do
             alias Proj.Util
             def a, do: Util.f()
           end

           defmodule Proj.Two do
             def b, do: Util.f()
           end
           """}
        ])

      assert labels(g, "Proj.One.a/0", "Proj.Util.f/0") != []
      assert labels(g, "Proj.Two.b/0", "Proj.Util.f/0") == []
    end

    test "a nested module inherits the aliases declared before it", %{tmp_dir: dir} do
      g =
        build(dir, [
          {"outer.ex",
           """
           defmodule Proj.Outer do
             alias Proj.Util

             defmodule Inner do
               def c, do: Util.f()
             end
           end
           """}
        ])

      assert labels(g, "Proj.Outer.Inner.c/0", "Proj.Util.f/0") != []
    end

    test "a non-literal as: registers nothing and does not crash", %{tmp_dir: dir} do
      g =
        build(dir, [
          {"weird.ex",
           """
           defmodule Proj.Weird do
             alias Proj.Util, as: @name
             def d, do: Util.f()
           end
           """}
        ])

      assert labels(g, "Proj.Weird.d/0", "Proj.Util.f/0") == []
    end

    test "aliases also resolve function references", %{tmp_dir: dir} do
      g =
        build(dir, [
          {"ref.ex",
           """
           defmodule Proj.Ref do
             alias Proj.Util, as: U
             def e, do: Enum.map([1], &U.helper/1)
           end
           """}
        ])

      assert {:calls, :capture_ref} in labels(g, "Proj.Ref.e/0", "Proj.Util.helper/1")
    end
  end

  describe "imports" do
    test "an unqualified call resolves through an import", %{tmp_dir: dir} do
      g =
        build(dir, [
          {"imp.ex",
           """
           defmodule Proj.Imp do
             import Proj.Util
             def run, do: helper(1)
           end
           """}
        ])

      assert {:calls, :import} in labels(g, "Proj.Imp.run/0", "Proj.Util.helper/1")
    end

    test "only: admits the listed functions and nothing else", %{tmp_dir: dir} do
      g =
        build(dir, [
          {"only.ex",
           """
           defmodule Proj.Only do
             import Proj.Util, only: [helper: 1]
             def run, do: {helper(1), other(2)}
           end
           """}
        ])

      assert labels(g, "Proj.Only.run/0", "Proj.Util.helper/1") != []
      assert labels(g, "Proj.Only.run/0", "Proj.Util.other/1") == []
    end

    test "except: removes the listed functions", %{tmp_dir: dir} do
      g =
        build(dir, [
          {"except.ex",
           """
           defmodule Proj.Except do
             import Proj.Util, except: [helper: 1]
             def run, do: {helper(1), other(2)}
           end
           """}
        ])

      assert labels(g, "Proj.Except.run/0", "Proj.Util.helper/1") == []
      assert labels(g, "Proj.Except.run/0", "Proj.Util.other/1") != []
    end

    test "an import inside a function applies to that function only", %{tmp_dir: dir} do
      g =
        build(dir, [
          {"local.ex",
           """
           defmodule Proj.Local do
             def with_import do
               import Proj.Util
               helper(1)
             end

             def without_import, do: helper(1)
           end
           """}
        ])

      assert labels(g, "Proj.Local.with_import/0", "Proj.Util.helper/1") != []
      assert labels(g, "Proj.Local.without_import/0", "Proj.Util.helper/1") == []
    end

    test "a call with the wrong arity makes no import edge", %{tmp_dir: dir} do
      g =
        build(dir, [
          {"arity.ex",
           """
           defmodule Proj.Arity do
             import Proj.Util
             def run, do: helper(1, 2)
           end
           """}
        ])

      assert Graph.out_edges(g, "Proj.Arity.run/0") == []
    end
  end

  describe "use-injected imports" do
    @dsl """
    defmodule Proj.Unrelated do
      def noop, do: :ok
    end

    defmodule Proj.DSL do
      defmacro __using__(_opts) do
        quote do
          import Proj.Util
        end
      end
    end
    """

    test "__using__ is credited to the module that defines it", %{tmp_dir: dir} do
      g =
        build(dir, [
          {"dsl.ex", @dsl},
          {"user.ex",
           """
           defmodule Proj.User do
             use Proj.DSL
             def run, do: helper(1)
           end
           """}
        ])

      assert {:calls, :use_import_ref} in labels(g, "Proj.User.run/0", "Proj.Util.helper/1")
    end

    test "use applies to the module that contains it, not to its siblings", %{tmp_dir: dir} do
      g =
        build(dir, [
          {"dsl.ex", @dsl},
          {"pair.ex",
           """
           defmodule Proj.Plain do
             def run, do: helper(1)
           end

           defmodule Proj.Using do
             use Proj.DSL
             def run, do: helper(1)
           end
           """}
        ])

      assert labels(g, "Proj.Using.run/0", "Proj.Util.helper/1") != []
      assert labels(g, "Proj.Plain.run/0", "Proj.Util.helper/1") == []
    end
  end

  test "a file that no longer parses on disk adds no call edges", %{tmp_dir: dir} do
    indexed = "defmodule Proj.Broken do
  def x, do: Proj.Util.f()
end
"
    path = Path.join(dir, "broken.ex")
    File.write!(path, "defmodule Proj.Broken do
  def x(
")
    {:ok, ast} = Sourceror.parse_string(indexed)
    ContextStore.put_ast(dir, path, Analysis.analyze(ast, indexed))

    g = build(dir, [{"empty.ex", ""}])

    assert Graph.has_vertex?(g, "Proj.Broken.x/0")
    assert labels(g, "Proj.Broken.x/0", "Proj.Util.f/0") == []
  end
end
