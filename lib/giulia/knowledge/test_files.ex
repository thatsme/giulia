defmodule Giulia.Knowledge.TestFiles do
  @moduledoc """
  Whether a project's source files have test files, for the heatmap's
  test-coverage signal, and whether a file is one of the tests.
  """

  @typedoc """
  `tests`: every `.exs` file under `<project>/test`, project-relative.
  `shared_basenames`: file names (without `.ex`) that more than one file
  under `<project>/lib` has.
  """
  @type index :: %{tests: MapSet.t(String.t()), shared_basenames: MapSet.t(String.t())}

  @doc """
  The test files and the shared source file names of a project, for
  `has_test_file_in?/2`. One walk of `test/` and one of `lib/`.
  """
  @spec test_file_index(String.t()) :: index()
  def test_file_index(project_path) do
    tests =
      project_path
      |> Path.join("test/**/*.exs")
      |> Path.wildcard()
      |> MapSet.new(&Path.relative_to(&1, project_path))

    shared_basenames =
      project_path
      |> Path.join("lib/**/*.ex")
      |> Path.wildcard()
      |> Enum.frequencies_by(&Path.basename(&1, ".ex"))
      |> Enum.filter(fn {_base, count} -> count > 1 end)
      |> MapSet.new(fn {base, _count} -> base end)

    %{tests: tests, shared_basenames: shared_basenames}
  end

  @doc """
  Whether a source file has a test file in a precomputed
  `test_file_index/1`, by four strategies, without touching the file system:
  the exact mirror (`lib/foo/bar.ex` → `test/foo/bar_test.exs`), a variant
  (`test/foo/bar_*_test.exs`), a subfolder (`test/foo/bar/*_test.exs`) and
  anywhere in the tree (`test/**/bar_*test.exs`). The last applies only when
  no other file under `lib/` is named `bar.ex`: with several, a test file
  named after one of them would credit them all.
  """
  @spec has_test_file_in?(String.t(), index()) :: boolean()
  def has_test_file_in?(source_path, %{tests: tests, shared_basenames: shared}) do
    rel =
      case Regex.run(~r"(lib/.+)$", source_path) do
        [_, match] -> match
        nil -> source_path
      end

    base = Path.basename(rel, ".ex")
    test_dir = rel |> String.replace_prefix("lib/", "test/") |> Path.dirname()

    exact =
      rel |> String.replace_prefix("lib/", "test/") |> String.replace_suffix(".ex", "_test.exs")

    anywhere? = not MapSet.member?(shared, base)

    MapSet.member?(tests, exact) or
      Enum.any?(tests, fn test_path ->
        dir = Path.dirname(test_path)
        name = Path.basename(test_path)

        # 2: test/foo/bar_*_test.exs   3: test/foo/bar/*_test.exs
        # 4: test/**/bar_*test.exs
        (dir == test_dir and glob_match?(name, base <> "_", "_test.exs")) or
          (dir == Path.join(test_dir, base) and String.ends_with?(name, "_test.exs")) or
          (anywhere? and glob_match?(name, base <> "_", "test.exs"))
      end)
  end

  @doc """
  Whether a file, by its path relative to the project, belongs to the tests: it
  is under `test/`, or under `apps/<app>/test/` of an umbrella, or its name ends
  in `_test.exs`.
  """
  @spec test_file?(String.t()) :: boolean()
  def test_file?(relative_path) do
    case Path.split(relative_path) do
      ["test", _ | _] -> true
      ["apps", _app, "test", _ | _] -> true
      _ -> String.ends_with?(relative_path, "_test.exs")
    end
  end

  # `prefix*suffix` with non-overlapping prefix and suffix.
  defp glob_match?(name, prefix, suffix) do
    byte_size(name) >= byte_size(prefix) + byte_size(suffix) and
      String.starts_with?(name, prefix) and String.ends_with?(name, suffix)
  end
end
