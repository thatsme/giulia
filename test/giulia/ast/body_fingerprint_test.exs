defmodule Giulia.AST.BodyFingerprintTest do
  @moduledoc """
  Two functions have one fingerprint exactly when their code differs only in
  names and layout. Every fixture is invented.
  """
  use ExUnit.Case, async: true

  alias Giulia.AST.Processor

  @body """
  total = Enum.sum(items)
  if total > limit, do: {:over, total - limit}, else: {:ok, total}
  """

  defp functions(source) do
    {:ok, info} = Processor.analyze_source(source, "lib/fixture.ex")
    info.functions
  end

  defp module(code, name \\ "Shop.Cart"), do: "defmodule #{name} do\n#{code}\nend\n"

  defp body(source, name) do
    source |> functions() |> Enum.find(&(&1.name == name)) |> Map.get(:body)
  end

  # The fingerprints of `f` in two modules with the given code.
  defp same?(left, right) do
    left = left |> module() |> body(:f)
    right = right |> module("Shop.Order") |> body(:f)
    assert is_binary(left.hash) and is_binary(right.hash)
    if left.hash == right.hash, do: assert(left.size == right.size)
    left.hash == right.hash
  end

  describe "the same code" do
    test "under other variable names" do
      assert same?(
               "def f(items, limit) do\n#{@body}\nend",
               "def f(rows, max) do\n" <>
                 (@body
                  |> String.replace("items", "rows")
                  |> String.replace("limit", "max")
                  |> String.replace("total", "sum")) <> "\nend"
             )
    end

    test "in another layout" do
      assert same?(
               "def f(a, b), do: if(a > 1_000, do: g(b, [1, 2]), else: {:none, b})",
               """
               def f(
                     a,
                     b
                   ) do
                 # a comment
                 if a > 1000 do
                   g b, [
                     1,
                     2
                   ]
                 else
                   {:none, b}
                 end
               end
               """
             )
    end

    test "under another name, visibility, doc and spec" do
      source =
        module("""
        @doc "Adds the tax."
        @spec with_tax(number()) :: number()
        def with_tax(price), do: round(price * 1.22) + 1

        defp gross(value), do: round(value * 1.22) + 1
        """)

      assert body(source, :with_tax).hash == body(source, :gross).hash
    end

    test "with several clauses, names starting anew in each" do
      assert same?(
               "def f([], acc), do: acc\ndef f([x | rest], acc) when x > 0, do: f(rest, [x | acc])",
               "def f([], out), do: out\ndef f([h | t], acc) when h > 0, do: f(t, [h | acc])"
             )
    end

    test "calling itself under another name, also through a default and a capture" do
      source =
        module("""
        def walk(list, n \\\\ 0)
        def walk([], n), do: n
        def walk([x | xs], n), do: if(x, do: walk(xs, n + 1), else: Enum.map(xs, &walk/1))

        def count(list, n \\\\ 0)
        def count([], n), do: n
        def count([x | xs], n), do: if(x, do: count(xs, n + 1), else: Enum.map(xs, &count/1))
        """)

      assert body(source, :walk) |> Map.take([:hash, :size]) ==
               body(source, :count) |> Map.take([:hash, :size])
    end

    test "naming one module through two aliases" do
      assert same?(
               "alias Shop.Store.Repo\ndef f(id), do: Repo.get(id, :item)",
               "alias Shop.Store, as: S\ndef f(id), do: S.Repo.get(id, :item)"
             )
    end

    # `x |> f(a)` compiles to `f(x, a)`.
    test "written with a pipe or as a call" do
      assert same?(
               "def f(x, a), do: x |> g(a) |> String.trim() |> h",
               "def f(x, a), do: h(String.trim(g(x, a)))"
             )

      assert same?(
               "def f(x, g), do: x |> g.() |> Map.get(:a)",
               "def f(x, g), do: Map.get(g.(x), :a)"
             )
    end

    test "with an unread value as _name or _" do
      assert same?(
               "def f(_opts, {_, b}), do: {:ok, b, 1}",
               "def f(_, {_first, b}), do: {:ok, b, 1}"
             )
    end

    test "with strings, sigils and heredocs in another notation" do
      assert same?(
               ~S'def f(x), do: {"a #{x} b", ~r/ab/i}',
               ~S'def f(y), do: {"a #{y} b", ~r{ab}i}'
             )
    end
  end

  describe "other code" do
    test "another literal of any kind" do
      for {left, right} <- [
            {"1", "2"},
            {"1", "1.0"},
            {~s("a"), ~s("b")},
            {~s("a"), ":a"},
            {":a", ":b"},
            {"nil", "false"},
            {"%{a: x}", "%{b: x}"},
            {"~r/a/", "~r/b/"},
            {"~r/a/i", "~r/a/"},
            {"[x]", "{x}"},
            {"{x, 1}", "[x, 1]"}
          ] do
        refute same?("def f(x), do: g(x, #{left})", "def f(x), do: g(x, #{right})"),
               "#{left} and #{right}"
      end
    end

    test "arguments the other way round, with or without a pipe" do
      refute same?("def f(a, b), do: a - b", "def f(a, b), do: b - a")
      refute same?("def f(a, b), do: a - b", "def f(b, a), do: a - b")
      refute same?("def f(x, a), do: x |> g(a)", "def f(x, a), do: g(a, x)")
    end

    test "clauses in another order, or one more" do
      refute same?(
               "def f(:a), do: 1\ndef f(x), do: x",
               "def f(x), do: x\ndef f(:a), do: 1"
             )

      refute same?("def f(:a), do: 1", "def f(:a), do: 1\ndef f(x), do: x")
    end

    test "one name that is two modules" do
      refute same?(
               "alias Shop.Repo\ndef f(id), do: Repo.get(id)",
               "alias Bank.Repo\ndef f(id), do: Repo.get(id)"
             )
    end

    # A repeated name asks for equal values; two underscores do not.
    test "a repeated _name against two underscores" do
      refute same?("def f({_a, _a}), do: :ok", "def f({_, _}), do: :ok")
      refute same?("def f({a, a}), do: :ok", "def f({a, b}), do: :ok")
    end

    test "another called function, captured function, attribute or field" do
      refute same?("def f(x), do: g(x)", "def f(x), do: h(x)")
      refute same?("def f(x), do: Enum.map(x, &g/1)", "def f(x), do: Enum.map(x, &h/1)")
      refute same?("def f(x), do: Enum.map(x, &A.g/1)", "def f(x), do: Enum.map(x, &A.h/1)")
      refute same?("def f(x), do: {x, @a}", "def f(x), do: {x, @b}")
      refute same?("def f(x), do: x.a", "def f(x), do: x.b")
    end

    test "another type of a binary segment, a guard or a default" do
      refute same?("def f(<<n::binary>>), do: n", "def f(<<n::bitstring>>), do: n")

      assert same?(
               "def f(<<l, n::binary-size(l)>>), do: n",
               "def f(<<k, m::binary-size(k)>>), do: m"
             )

      refute same?("def f(x) when x > 1, do: x", "def f(x), do: x")
      refute same?("def f(x \\\\ 1), do: x", "def f(x \\\\ 2), do: x")
    end

    test "a rescued error against a plain result" do
      refute same?(
               "def f(x) do\n g(x)\nrescue\n _ -> :error\nend",
               "def f(x) do\n g(x)\nelse\n _ -> :error\nend"
             )
    end
  end

  describe "what is recorded" do
    test "names with a meaning of their own in each module" do
      source =
        module("""
        import Shop.Money
        @rate 2
        def f(x), do: {x |> tax(@rate), helper(x), __MODULE__, Enum.map(x, &helper/1), length(x)}
        """)

      assert body(source, :f).module_names == ["@rate", "__MODULE__", "helper/1", "tax/2"]
    end

    test "the size counts names, literals, calls and operators, not layout" do
      # x, x, +, 1
      assert body(module("def f(x), do: x + 1"), :f).size == 4
      assert body(module("def f(x) do\n  x + 1\nend"), :f).size == 4
      # x, Map.get, Map, x, :a
      assert body(module("def f(x), do: x |> Map.get(:a)"), :f).size == 5
      # both clauses: :a, 1, x, x
      assert body(module("def f(:a), do: 1\ndef f(x), do: x"), :f).size == 4
    end

    test "the last line of the last clause" do
      source = "defmodule A do\n  def f(1), do: 1\n\n  def f(x) do\n    x\n  end\nend\n"

      assert %{line: 2, body: %{end_line: 6}} =
               source |> functions() |> Enum.find(&(&1.name == :f))
    end
  end

  describe "no fingerprint" do
    test "for what is not a written function" do
      source = """
      defmodule Shop.Gen do
        require Record
        Record.defrecord(:item, id: nil)
        defmacro __using__(_) do
          quote do
            def injected(x), do: {:ok, x, 1}
          end
        end

        for name <- [:a, :b], do: def(unquote(name)(x), do: {:ok, x, 1})
        defdelegate size(x), to: Map
        def no_body(x)
        defguard is_big(x) when x > 1
      end

      defmodule Shop.Error do
        defexception [:message]
      end

      defprotocol Shop.Price do
        def of(item)
      end
      """

      assert [_ | _] = found = functions(source)
      assert Enum.reject(found, &(not Map.has_key?(&1, :body))) == []
    end

    test "in a file whose opening comment says it is generated and not to be edited" do
      code = module("def f(x), do: {:ok, x}")
      assert body("# Generated by a tool.\n#\n# Do not edit.\n" <> code, :f) == nil
      assert body("# The list is generated at start.\n" <> code, :f) != nil
      assert body(code <> "# generated, do not edit\n", :f) != nil
    end

    test "a file without functions, an empty one and one that does not parse" do
      assert functions("defmodule A do\nend\n") == []
      assert functions("") == []
      assert {:error, _} = Processor.analyze_source("defmodule A do", "lib/a.ex")
    end
  end

  test "each module of a multi-type defimpl has the fingerprint of the one function" do
    source = "defimpl Shop.Price, for: [Shop.A, Shop.B] do\n  def of(x), do: x.price * 2\nend\n"
    assert [%{line: 2, body: body}, %{line: 2, body: body}] = functions(source)
  end
end
