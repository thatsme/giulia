defmodule Giulia.Knowledge.GeneratedDefinitionsTest do
  @moduledoc """
  Functions that `defrecord`/`defexception` generate are part of the
  module's surface (graph vertices, function lists) but are not authored
  code: they must never be reported as dead code or as missing a @spec.
  """
  use ExUnit.Case, async: false

  alias Giulia.AST.Analysis
  alias Giulia.Context.Store, as: ContextStore
  alias Giulia.Knowledge.Store

  @project "/test/generated_definitions_project"

  @source """
  defmodule Gen.Error do
    defexception [:message]
  end

  defmodule Gen.Rec do
    require Record
    Record.defrecord(:point, x: 0, y: 0)

    @spec unused(term()) :: term()
    def unused(x), do: x
  end
  """

  setup do
    if Process.whereis(ContextStore) == nil, do: start_supervised!({ContextStore, []})
    if Process.whereis(Store) == nil, do: start_supervised!({Store, []})
    ContextStore.clear_asts(@project)
    on_exit(fn -> ContextStore.clear_asts(@project) end)

    {:ok, ast} = Sourceror.parse_string(@source)
    ContextStore.put_ast(@project, "lib/gen.ex", Analysis.analyze(ast, @source))
    :ok = Store.rebuild(@project, ContextStore.all_asts(@project))
    :ok
  end

  test "generated functions are listed with their definer" do
    functions = ContextStore.Query.list_functions(@project, nil)

    assert %{generated: :defexception} =
             Enum.find(functions, &(&1.module == "Gen.Error" and &1.name == :exception))

    assert %{generated: :defrecord, arity: 2} =
             Enum.find(functions, &(&1.module == "Gen.Rec" and &1.name == :point))
  end

  test "every record arity is a graph vertex" do
    graph = Store.graph(@project)
    for arity <- 0..2, do: assert(Graph.has_vertex?(graph, "Gen.Rec.point/#{arity}"))
  end

  test "generated functions are not dead code; an uncalled authored def is" do
    {:ok, %{dead: dead}} = Store.find_dead_code(@project)
    names = Enum.map(dead, &{&1.module, &1.name})

    assert {"Gen.Rec", "unused"} in names
    refute Enum.any?(names, fn {_, name} -> name in ["exception", "message", "point"] end)
  end

  test "generated functions are not missing_spec violations" do
    {:ok, %{by_file: by_file}} = Giulia.Knowledge.Conventions.conventions(@project)

    flagged =
      for {_file, vs} <- by_file, v <- vs, v.rule == "missing_spec", do: v.message

    refute Enum.any?(flagged, &(&1 =~ "exception" or &1 =~ "message"))
  end
end
