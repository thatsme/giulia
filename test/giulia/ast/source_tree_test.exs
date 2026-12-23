defmodule Giulia.AST.SourceTreeTest do
  # Invariant: a file attached once answers with the text and tree of that
  # moment, and the tree is the one Sourceror builds, without its comments.
  use ExUnit.Case, async: true

  alias Giulia.AST.SourceTree

  @moduletag :tmp_dir

  defp write(dir, name, source) do
    path = Path.join(dir, name)
    File.write!(path, source)
    path
  end

  defp without_comments(ast) do
    Macro.prewalk(ast, fn
      {form, meta, args} when is_list(meta) ->
        {form, Keyword.drop(meta, [:leading_comments, :trailing_comments]), args}

      other ->
        other
    end)
  end

  test "the tree equals Sourceror's apart from comments, on every file of lib" do
    paths = Path.wildcard("lib/**/*.ex")
    assert paths != []

    for path <- paths do
      {:ok, expected} = path |> File.read!() |> Sourceror.parse_string()
      {:ok, tree} = SourceTree.tree(path, %{})
      assert {path, tree} == {path, without_comments(expected)}
    end
  end

  test "an attached file keeps its text and tree when it changes on disk", %{tmp_dir: dir} do
    path = write(dir, "a.ex", "defmodule Before, do: nil")
    %{^path => data} = SourceTree.attach(%{path => %{modules: []}})
    write(dir, "a.ex", "defmodule After, do: nil")

    assert {:ok, "defmodule Before, do: nil"} = SourceTree.source(path, data)
    assert {:ok, {:defmodule, _, [{:__aliases__, _, [:Before]}, _]}} = SourceTree.tree(path, data)
    assert data.modules == []

    assert {:ok, {:defmodule, _, [{:__aliases__, _, [:After]}, _]}} = SourceTree.tree(path, %{})
  end

  test "a missing file and one that does not parse are errors, attached or not", ctx do
    missing = Path.join(ctx.tmp_dir, "missing.ex")
    broken = write(ctx.tmp_dir, "broken.ex", "defmodule Broken do")
    not_text = write(ctx.tmp_dir, "latin.ex", <<"x = \"", 0xE9, "\"">>)
    attached = SourceTree.attach(%{missing => %{}, broken => %{}, not_text => %{}})

    for path <- [missing, broken, not_text], data <- [%{}, attached[path]] do
      assert {^path, {:error, _reason}} = {path, SourceTree.tree(path, data)}
    end

    assert {:error, :enoent} = SourceTree.source(missing, attached[missing])
    assert {:ok, "defmodule Broken do"} = SourceTree.source(broken, attached[broken])
  end

  test "an empty file has an empty tree, and no files attach to none", %{tmp_dir: dir} do
    path = write(dir, "empty.ex", "")
    assert {:ok, {:__block__, _, []}} = SourceTree.tree(path, %{})
    assert SourceTree.attach(%{}) == %{}
  end
end
