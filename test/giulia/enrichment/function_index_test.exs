defmodule Giulia.Enrichment.FunctionIndexTest do
  @moduledoc """
  Where a tool's `file:line` falls in the indexed functions: ranges from
  one function's first line to the next one's, relative paths, ambiguity.
  """
  use ExUnit.Case, async: false

  alias Giulia.Context.Store
  alias Giulia.Enrichment.FunctionIndex

  setup do
    project = Path.join(System.tmp_dir!(), "giulia_fn_index_#{System.unique_integer([:positive])}")
    on_exit(fn -> Store.clear_asts(project) end)

    path = Path.join(project, "lib/a.ex")

    Store.put_ast(project, path, %{
      modules: [%{name: "A", line: 1}, %{name: "A.Inner", line: 30}],
      functions: [
        %{module: "A", name: :first, arity: 1, line: 3, type: :def},
        %{module: "A", name: :second, arity: 0, line: 10, type: :defp},
        %{module: "A.Inner", name: :last, arity: 2, line: 31, type: :def}
      ]
    })

    %{project: project, index: FunctionIndex.build(project), path: path}
  end

  test "ranges run to the line before the next function; the last to the end", %{index: index} do
    assert [
             %{function: "first", line_start: 3, line_end: 9},
             %{function: "second", line_start: 10, line_end: 30},
             %{function: "last", module: "A.Inner", line_start: 31, line_end: :infinity}
           ] = FunctionIndex.functions_in(index, "lib/a.ex")
  end

  test "relative and absolute paths resolve; unknown files and nil do not", %{index: index, path: path} do
    assert FunctionIndex.indexed_path(index, "lib/a.ex") == path
    assert FunctionIndex.indexed_path(index, path) == path
    assert FunctionIndex.indexed_path(index, "lib/b.ex") == nil
    assert FunctionIndex.indexed_path(index, nil) == nil
    assert FunctionIndex.functions_in(index, "lib/b.ex") == []
  end

  test "resolve/3: a function, the module, or no line", %{index: index} do
    assert {:function, %{function: "first"}} = FunctionIndex.resolve(index, "lib/a.ex", 9)
    assert {:function, %{function: "last"}} = FunctionIndex.resolve(index, "lib/a.ex", 500)
    assert {:module, "A"} = FunctionIndex.resolve(index, "lib/a.ex", 2)
    assert {:module, "A"} = FunctionIndex.resolve(index, "lib/a.ex", nil)
    assert {:module, "A"} = FunctionIndex.resolve(index, "lib/a.ex", 0)
    assert {:module, "A"} = FunctionIndex.resolve(index, "lib/a.ex", -1)
    assert {:module, "Prod"} = FunctionIndex.resolve(index, "config/prod.exs", 4)
    assert {:module, "Unknown"} = FunctionIndex.resolve(index, nil, 4)
  end

  # Protects: a line inside functions of different names (overlapping
  # clauses of interleaved definitions) is not given to either one.
  test "a line covered by functions of different names is ambiguous", %{project: project} do
    path = Path.join(project, "lib/c.ex")

    Store.put_ast(project, path, %{
      modules: [%{name: "C", line: 1}],
      functions: [
        %{module: "C", name: :x, arity: 1, line: 5, type: :def},
        %{module: "C", name: :y, arity: 1, line: 5, type: :def}
      ]
    })

    index = FunctionIndex.build(project)
    assert {:module_ambiguous, "C"} = FunctionIndex.resolve(index, "lib/c.ex", 5)
  end

  test "a project with nothing indexed" do
    index = FunctionIndex.build("/nonexistent/project")
    assert index.files == %{}
    assert {:module, "X"} = FunctionIndex.resolve(index, "lib/x.ex", 1)
  end
end
