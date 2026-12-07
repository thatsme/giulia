defmodule Giulia.Knowledge.UndefinedCalls.UsingTest do
  @moduledoc """
  Only Elixir/OTP modules are expanded in the daemon's VM; every way an
  expansion can fail comes back as an error naming the failure; quoted
  bodies are read with the compiler's alias hygiene.
  """
  use ExUnit.Case, async: true

  alias Giulia.AST.LexicalScope
  alias Giulia.Knowledge.UndefinedCalls.Using

  defmodule Raising do
    defmacro __using__(_), do: raise("boom")
  end

  defmodule Throwing do
    defmacro __using__(_), do: throw(:nope)
  end

  defmodule Exiting do
    defmacro __using__(_), do: exit(:bye)
  end

  defmodule Hanging do
    defmacro __using__(_), do: Process.sleep(:infinity)
  end

  describe "trusted_module/1" do
    test "Elixir and OTP modules are trusted" do
      assert {:ok, GenServer} = Using.trusted_module("GenServer")
      assert {:ok, ExUnit.Case} = Using.trusted_module("ExUnit.Case")
      assert {:ok, :lists} = Using.trusted_module("lists")
    end

    test "dependencies, test modules, unknown and empty names are not" do
      assert :not_trusted = Using.trusted_module("Jason")
      assert :not_trusted = Using.trusted_module(inspect(Raising))
      assert :not_trusted = Using.trusted_module("No.Such.Module")
      assert :not_trusted = Using.trusted_module("")
    end
  end

  describe "exports/1" do
    test "functions and macros of an Elixir module, exports of an Erlang one" do
      assert {:ok, bitwise} = Using.exports("Bitwise")
      assert MapSet.member?(bitwise, {:band, 2})
      assert {:ok, lists} = Using.exports("lists")
      assert MapSet.member?(lists, {:reverse, 1})
      assert :not_trusted = Using.exports("Jason")
    end
  end

  describe "expansion" do
    test "a trusted module expands into its imports" do
      assert {:ok, c} = Using.expand_stdlib("ExUnit.Case", "async: true")
      modules = for %{type: :import, module: m} <- c.directives, do: m
      assert "ExUnit.Assertions" in modules and "ExUnit.Callbacks" in modules
    end

    test "an untrusted module is never expanded" do
      assert :not_trusted = Using.expand_stdlib("Plug.Router", nil)
    end

    test "a trusted module without __using__ contributes nothing" do
      assert {:ok, %{defs: [], directives: []}} = Using.expand_stdlib("Enum", nil)
    end

    test "raise, throw, exit and timeout are errors naming the failure" do
      assert {:error, "raised RuntimeError"} = Using.expand_module(Raising, [], "R", 1_000)
      assert {:error, "throw"} = Using.expand_module(Throwing, [], "T", 1_000)
      assert {:error, "exit"} = Using.expand_module(Exiting, [], "E", 1_000)
      assert {:error, "timed out after 50 ms"} = Using.expand_module(Hanging, [], "H", 50)
    end
  end

  describe "from_quote/3" do
    defp contribution(source, origin \\ "Proj.P") do
      {:ok, body} = Sourceror.parse_string(source)
      scope = %{LexicalScope.new() | module: origin, aliases: %{"Util" => "Proj.Util"}}
      Using.from_quote(body, scope, origin)
    end

    test "aliases resolve where the quote is written; __MODULE__ stays the caller's" do
      c = contribution("import Util\nimport __MODULE__.Helpers\nimport unquote(__MODULE__)\n")
      assert Enum.map(c.directives, & &1.module) == ["Proj.Util", "__MODULE__.Helpers", "Proj.P"]
    end

    test "definitions, hooks and gaps are collected" do
      c =
        contribution("""
        def injected(x), do: x
        def unquote(:computed)(), do: 1
        @before_compile Proj.Hooks
        unquote(extra)
        """)

      assert [%{name: :injected, arity: 1}] = c.defs
      assert c.before_compile == ["Proj.Hooks"]

      assert %{cause: "computed_def", subject: "Proj.P"} in c.gaps
      assert %{cause: "unquote_in_using", subject: "Proj.P"} in c.gaps
    end

    test "an empty body contributes nothing" do
      assert Using.from_quote(nil, LexicalScope.new(), "Proj.P") == Using.empty()
    end
  end
end
