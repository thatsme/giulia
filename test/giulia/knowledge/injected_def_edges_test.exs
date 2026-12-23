defmodule Giulia.Knowledge.InjectedDefEdgesTest do
  # A `def` in the quote of a project's `__using__` is compiled into every
  # module that uses it and is no function of the source there. Invariant: what
  # it calls has the using module as its caller, labelled {:calls, :injected_def}.
  use ExUnit.Case, async: true

  alias Giulia.AST.Processor
  alias Giulia.Knowledge.Builder

  @moduletag :tmp_dir

  @target """
  defmodule In.Target do
    def run(x), do: x
    def other(x), do: x
  end
  """

  defp template(name, body) do
    """
    defmodule #{name} do
      alias In.Target, as: T

      defmacro __using__(_opts) do
        quote do
          #{body}
        end
      end
    end
    """
  end

  defp edges(dir, sources) do
    ast_data =
      for {source, i} <- Enum.with_index(sources), into: %{} do
        path = Path.join(dir, "source_#{i}.ex")
        File.write!(path, source)
        {:ok, data} = Processor.analyze_file(path)
        {path, data}
      end

    for %{v1: from, v2: to, label: {:calls, :injected_def}} <-
          Graph.edges(Builder.build_graph(ast_data)),
        do: {from, to}
  end

  test "every module that uses the template is a caller", %{tmp_dir: dir} do
    users = """
    defmodule In.A do
      use In.Base
    end

    defmodule In.B do
      alias In.Base, as: Short
      use Short, level: 1
    end

    defmodule In.C do
      def base, do: In.Base
    end
    """

    base = template("In.Base", "def go(x), do: T.run(x)")

    assert Enum.sort(edges(dir, [@target, base, users])) ==
             [{"In.A", "In.Target.run/1"}, {"In.B", "In.Target.run/1"}]
  end

  test "names of the template resolve there, local calls in the using module", %{tmp_dir: dir} do
    base =
      template("In.Base", """
      defp go(x), do: x |> own() |> __MODULE__.also()
      """)

    user = """
    defmodule In.User do
      use In.Base
      alias In.Other, as: T
      def own(x), do: x
      def also(x), do: x
    end
    """

    assert Enum.sort(edges(dir, [@target, base, user])) ==
             [{"In.User", "In.User.also/1"}, {"In.User", "In.User.own/1"}]
  end

  test "a template used by another template reaches the module", %{tmp_dir: dir} do
    inner = template("In.Inner", "def go(x), do: T.run(x)")
    outer = template("In.Outer", "use In.Inner")

    user = """
    defmodule In.User do
      use In.Outer
    end
    """

    assert edges(dir, [@target, inner, outer, user]) == [{"In.User", "In.Target.run/1"}]
  end

  test "templates that use each other end", %{tmp_dir: dir} do
    one = template("In.One", "use In.Two\ndef go(x), do: T.run(x)")
    two = template("In.Two", "use In.One")

    user = """
    defmodule In.User do
      use In.One
    end
    """

    assert edges(dir, [@target, one, two, user]) == [{"In.User", "In.Target.run/1"}]
  end

  test "a function the module defines itself, and unknown targets, add no edge",
       %{tmp_dir: dir} do
    base =
      template("In.Base", """
      def go(x), do: T.run(x)
      def lost(x), do: T.missing(x)
      def dynamic(x), do: unquote(x).run(x)
      defoverridable go: 1
      """)

    user = """
    defmodule In.User do
      use In.Base
      def go(x), do: x
    end
    """

    assert edges(dir, [@target, base, user]) == []
  end

  test "code of __using__ outside the quote is not injected", %{tmp_dir: dir} do
    base = """
    defmodule In.Base do
      defmacro __using__(opts) do
        In.Target.run(opts)
        quote do: @opts(unquote(opts))
      end
    end
    """

    user = """
    defmodule In.User do
      use In.Base
    end
    """

    assert edges(dir, [@target, base, user]) == []
  end
end
