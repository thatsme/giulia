defmodule Giulia.AST.ExtractionDefinitionsTest do
  @moduledoc """
  Definitions that `def` scanning alone misses: record macros, exception
  callbacks, and computed names. Computed definitions must surface as
  gaps on their module (never as a function literally named `unquote`),
  and import/alias/use options must survive extraction.
  """
  use ExUnit.Case, async: true

  alias Giulia.AST.Extraction

  defp definitions(source) do
    {:ok, ast} = Sourceror.parse_string(source)
    Extraction.extract_definitions(ast)
  end

  defp signatures(functions),
    do: Enum.map(functions, &{&1.module, &1.name, &1.min_arity, &1.arity, &1.type})

  defp imports(source) do
    {:ok, ast} = Sourceror.parse_string(source)
    Extraction.extract_imports(ast)
  end

  describe "records" do
    test "defrecordp and Record.defrecord with a literal name define name/0..2" do
      {funcs, gaps} =
        definitions("""
        defmodule R do
          require Record
          defrecordp :state, a: 1
          Record.defrecord(:rsa_priv, [:key])
        end
        """)

      assert {"R", :state, 0, 2, :defmacrop} in signatures(funcs)
      assert {"R", :rsa_priv, 0, 2, :defmacro} in signatures(funcs)
      assert Enum.all?(funcs, &(&1.generated in [:defrecord, :defrecordp]))
      assert gaps == []
    end

    test "a record with a computed name is a gap, not a function" do
      {funcs, gaps} =
        definitions("""
        defmodule R do
          for name <- [:a, :b], do: defrecord(name, [:x])
        end
        """)

      assert funcs == []
      assert [%{module: "R", kind: :computed_record, line: 2}] = gaps
    end
  end

  describe "defexception" do
    test "defines exception/1, and message/1 when a :message field exists" do
      {funcs, _} = definitions("defmodule E do\n  defexception [:message, :code]\nend\n")

      assert Enum.sort(Enum.map(funcs, &{&1.name, &1.arity})) == [exception: 1, message: 1]
    end

    test "keyword fields without :message define exception/1 only" do
      {funcs, _} = definitions("defmodule E do\n  defexception reason: nil\nend\n")
      assert Enum.map(funcs, &{&1.name, &1.arity}) == [exception: 1]
    end

    test "an explicit message/1 wins over the generated one" do
      {funcs, _} =
        definitions("""
        defmodule E do
          defexception [:message]
          def message(e), do: "x" <> e.message
        end
        """)

      message = Enum.find(funcs, &(&1.name == :message))
      refute Map.has_key?(message, :generated)
      assert message.line == 3
    end

    test "a non-literal field list is a gap" do
      {funcs, gaps} = definitions("defmodule E do\n  defexception @fields\nend\n")
      assert funcs == []
      assert [%{kind: :computed_exception_fields}] = gaps
    end
  end

  describe "computed definitions" do
    test "def unquote(name) in every head form is a gap and never an unquote/N function" do
      {funcs, gaps} =
        definitions("""
        defmodule C do
          for name <- [:a, :b] do
            def unquote(name)(x), do: x
            def unquote(name)(), do: 1
            def unquote(name)(x) when is_integer(x), do: x
          end

          def unquote(:c), do: 2
          def real(x), do: x
        end
        """)

      assert Enum.map(funcs, & &1.name) == [:real]
      assert length(gaps) == 4
      assert Enum.all?(gaps, &(&1.module == "C" and &1.kind == :computed_def))
    end

    test "computed defs inside a quote are templates, not gaps of the defining module" do
      {_funcs, gaps} =
        definitions("""
        defmodule Using do
          defmacro __using__(names) do
            quote do
              for n <- unquote(names), do: def(unquote(n)(), do: 1)
            end
          end
        end
        """)

      assert gaps == []
    end

    test "a gap in a nested module belongs to the nested module" do
      {_funcs, gaps} =
        definitions("""
        defmodule Outer do
          defmodule Inner do
            def unquote(:x)(), do: 1
          end
        end
        """)

      assert [%{module: "Outer.Inner"}] = gaps
    end

    test "an empty or unparseable input yields no functions and no gaps" do
      assert Extraction.extract_definitions(nil) == {[], []}
      assert definitions("") == {[], []}
    end
  end

  # Invariant: `impl: true` marks exactly the definitions an `@impl` (other
  # than `@impl false`) precedes in the same module; dead code treats them
  # as callbacks of a behaviour the project may not define.
  describe "@impl" do
    test "marks the definition it precedes, whatever the behaviour" do
      {funcs, _} =
        definitions("""
        defmodule S do
          use Some.Library.Server
          @impl true
          def init(a, b), do: {a, b}
          def init(a), do: a
          @impl Some.Library.Server
          def handle_read(uri, frame), do: {uri, frame}
          def helper, do: :ok
        end
        """)

      impl = for f <- funcs, Map.get(f, :impl), do: {f.name, f.arity}
      assert Enum.sort(impl) == [handle_read: 2, init: 2]
    end

    test "@impl false marks nothing" do
      {funcs, _} = definitions("defmodule S do\n  @impl false\n  def run, do: :ok\nend\n")

      assert [%{name: :run} = run] = funcs
      refute Map.has_key?(run, :impl)
    end

    test "a pending @impl does not cross into another module" do
      {funcs, _} =
        definitions("""
        defmodule A do
          @impl true
        end

        defmodule B do
          def run, do: :ok
        end
        """)

      assert [%{module: "B", name: :run} = run] = funcs
      refute Map.has_key?(run, :impl)
    end

    test "every sibling of a multi-type defimpl is marked" do
      {funcs, _} =
        definitions("""
        defimpl P, for: [X, Y] do
          @impl true
          def go(v), do: v
        end
        """)

      assert Enum.sort(for f <- funcs, f.impl, do: f.module) == ["P.X", "P.Y"]
    end
  end

  describe "directive options" do
    test "import keeps only:/except: as name/arity strings or a kind" do
      [only, kind, except] =
        imports("""
        import Foo, only: [bar: 1, baz: 2]
        import Foo, only: :macros
        import Foo, except: [bar: 1]
        """)

      assert only.only == ["bar/1", "baz/2"]
      assert kind.only == "macros"
      assert except.except == ["bar/1"]
    end

    test "a non-literal only: is recorded as unresolved, not dropped" do
      [imp] = imports("import Foo, only: ~w(a b)a")
      assert imp.only == "unresolved"
    end

    test "alias and require keep as:" do
      [alias_info, require_info] = imports("alias Foo.Bar, as: Baz\nrequire Logger, as: L\n")
      assert alias_info.module == "Foo.Bar" and alias_info.as == "Baz"
      assert require_info.as == "L"
    end

    test "use keeps its options as source text" do
      [use_info] = imports("use GenServer, restart: :temporary")
      assert use_info.opts =~ "restart: :temporary"
    end

    test "an Erlang module import is recorded with its options" do
      [imp] = imports("import :math, only: [pi: 0]")
      assert imp.module == "math" and imp.only == ["pi/0"]
    end

    test "directives without options carry no option keys" do
      [imp] = imports("import Foo")
      assert Map.keys(imp) |> Enum.sort() == [:line, :module, :type]
    end
  end
end
