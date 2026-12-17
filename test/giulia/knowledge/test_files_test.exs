defmodule Giulia.Knowledge.TestFilesTest do
  @moduledoc """
  `has_test_file_in?/2` (one walk of test/, used by heatmap) must answer
  exactly as the glob-based `find_test_file/2` does, for every strategy.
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

  @sources [
    "lib/foo/exact.ex",
    "lib/foo/variant.ex",
    "lib/foo/subdir.ex",
    "lib/other/tree.ex",
    "lib/foo/near.ex",
    "lib/foo/missing.ex",
    "lib/foo/variant_race.ex"
  ]

  setup %{tmp_dir: dir} do
    for rel <- @tests do
      path = Path.join(dir, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "")
    end

    :ok
  end

  test "agrees with has_test_file?/2 on every strategy and on misses", %{tmp_dir: dir} do
    index = TestFiles.test_file_index(dir)

    for rel <- @sources do
      source = Path.join(dir, rel)

      assert TestFiles.has_test_file_in?(source, index) ==
               (TestFiles.find_test_file(source, dir) != nil),
             "disagreement for #{rel}"
    end

    assert TestFiles.has_test_file_in?(Path.join(dir, "lib/foo/exact.ex"), index)
    refute TestFiles.has_test_file_in?(Path.join(dir, "lib/foo/missing.ex"), index)
  end

  test "a project without test/ has an empty index and no tests", %{tmp_dir: dir} do
    File.rm_rf!(Path.join(dir, "test"))
    index = TestFiles.test_file_index(dir)

    assert MapSet.size(index) == 0
    refute TestFiles.has_test_file_in?(Path.join(dir, "lib/foo/exact.ex"), index)
  end
end
