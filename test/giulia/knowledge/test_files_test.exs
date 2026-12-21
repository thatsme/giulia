defmodule Giulia.Knowledge.TestFilesTest do
  @moduledoc """
  `has_test_file_in?/2` (one walk of test/ and lib/, used by the heatmap)
  finds a test file by each of its four strategies, and nothing else: not a
  `.ex` file in test/, not a module without one, not a module whose file
  name other lib files share through a test file elsewhere in the tree.
  """
  use ExUnit.Case, async: true

  alias Giulia.Knowledge.TestFiles

  @moduletag :tmp_dir

  @tests [
    "test/foo/exact_test.exs",
    "test/foo/variant_race_test.exs",
    "test/foo/subdir/anything_test.exs",
    "test/elsewhere/deep/tree_x_test.exs",
    "test/foo/near_test.ex"
  ]

  # Source file => whether it has a test file, and by which strategy.
  @expected %{
    # exact mirror
    "lib/foo/exact.ex" => true,
    "lib/foo/variant_race.ex" => true,
    # variant: test/foo/variant_*_test.exs
    "lib/foo/variant.ex" => true,
    # subfolder: test/foo/subdir/*_test.exs
    "lib/foo/subdir.ex" => true,
    # anywhere in the tree: test/**/tree_*test.exs
    "lib/other/tree.ex" => true,
    # a .ex file under test/ is not a test file
    "lib/foo/near.ex" => false,
    "lib/foo/missing.ex" => false
  }

  setup %{tmp_dir: dir} do
    for rel <- @tests do
      path = Path.join(dir, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "")
    end

    :ok
  end

  test "finds a test file by each strategy, and reports misses", %{tmp_dir: dir} do
    index = TestFiles.test_file_index(dir)

    for {rel, expected} <- @expected do
      assert TestFiles.has_test_file_in?(Path.join(dir, rel), index) == expected,
             "wrong answer for #{rel}"
    end
  end

  test "a project without test/ has an empty index and no tests", %{tmp_dir: dir} do
    File.rm_rf!(Path.join(dir, "test"))
    index = TestFiles.test_file_index(dir)

    assert MapSet.size(index.tests) == 0
    refute TestFiles.has_test_file_in?(Path.join(dir, "lib/foo/exact.ex"), index)
  end

  # Invariant: a test file found only by name elsewhere in the tree does not
  # credit a module whose file name other lib files share (routers/monitor.ex
  # credited by test/runtime/monitor_test.exs); the mirror still credits one.
  test "a file name shared under lib/ is not matched anywhere in the tree", %{tmp_dir: dir} do
    for rel <- ["lib/a/tree.ex", "lib/b/tree.ex", "test/a/tree_test.exs"] do
      path = Path.join(dir, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "")
    end

    index = TestFiles.test_file_index(dir)

    assert MapSet.member?(index.shared_basenames, "tree")
    assert TestFiles.has_test_file_in?(Path.join(dir, "lib/a/tree.ex"), index)
    refute TestFiles.has_test_file_in?(Path.join(dir, "lib/b/tree.ex"), index)
    refute TestFiles.has_test_file_in?(Path.join(dir, "lib/other/tree.ex"), index)
  end

  test "a project without lib/ shares no file names", %{tmp_dir: dir} do
    index = TestFiles.test_file_index(dir)

    assert MapSet.size(index.shared_basenames) == 0
    assert TestFiles.has_test_file_in?(Path.join(dir, "lib/other/tree.ex"), index)
  end
end
