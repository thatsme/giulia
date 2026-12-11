defmodule Giulia.AST.ExtractionAtomsCallbacksTest do
  @moduledoc """
  Extraction of shapes that Sourceror's literal wrapping hid: atom-named
  modules, `@behaviour :atom`, `@callback ... when ...`, and callback
  ownership in files that define several modules.
  """
  use ExUnit.Case, async: true

  alias Giulia.AST.Extraction

  defp parse(source) do
    {:ok, ast} = Sourceror.parse_string(source)
    ast
  end

  describe "atom-named modules" do
    # Sourceror wraps the atom as {:__block__, _, [atom]}; the module was skipped.
    test "an Erlang-style atom module is extracted with its functions" do
      ast = parse("defmodule :vigil_codec do\n  def encode(x), do: x\nend\n")

      assert [%{name: "vigil_codec"}] = Extraction.extract_modules(ast)
      assert [%{name: :encode, module: "vigil_codec"}] = Extraction.extract_functions(ast)
    end

    test "an :\"Elixir.X\" atom names the Elixir module X" do
      ast = parse("defmodule :\"Elixir.Foo.Bar\" do\nend\n")
      assert [%{name: "Foo.Bar"}] = Extraction.extract_modules(ast)
    end

    test "an atom module nested in another module is not prefixed" do
      ast = parse("defmodule Outer do\n  defmodule :inner do\n  end\nend\n")
      assert ["Outer", "inner"] = Enum.map(Extraction.extract_modules(ast), & &1.name)
    end

    test "a non-atom, non-alias module name is still skipped" do
      ast = parse("defmodule name() do\nend\n")
      assert Extraction.extract_modules(ast) == []
    end
  end

  describe "@behaviour with an atom" do
    test "@behaviour :supervisor is recorded" do
      ast = parse("defmodule S do\n  @behaviour :supervisor\nend\n")
      assert [%{type: :behaviour, module: "supervisor"}] = Extraction.extract_imports(ast)
    end
  end

  describe "extract_callbacks/1" do
    test "a callback with a when clause is extracted with its arity" do
      ast =
        parse("""
        defmodule B do
          @callback encode(value, opts) :: {:ok, value} when value: term(), opts: keyword()
          @callback plain() :: :ok
        end
        """)

      callbacks = Extraction.extract_callbacks(ast)
      assert Enum.map(callbacks, &{&1.function, &1.arity}) == [{:encode, 2}, {:plain, 0}]
    end

    test "each callback carries the module that declares it" do
      ast =
        parse("""
        defmodule First do
          def helper, do: :ok
        end

        defmodule Second do
          @callback run(term()) :: :ok
          @optional_callbacks [run: 1]

          defmodule Inner do
            @callback stop() :: :ok
          end
        end
        """)

      assert [run, stop] = Extraction.extract_callbacks(ast)
      assert %{function: :run, module: "Second", optional: true} = run
      assert %{function: :stop, module: "Second.Inner", optional: false} = stop
    end

    test "a callback outside any module has a nil module" do
      ast = parse("@callback loose() :: :ok\n")
      assert [%{function: :loose, module: nil}] = Extraction.extract_callbacks(ast)
    end

    test "a file with no callbacks yields an empty list" do
      assert Extraction.extract_callbacks(parse("defmodule N do\nend\n")) == []
    end
  end
end
