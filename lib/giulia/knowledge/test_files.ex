defmodule Giulia.Knowledge.TestFiles do
  @moduledoc """
  Finds the test files of a project's source files, for the heatmap's
  test-coverage signal and the insights that name a module's test file.
  """

  @doc """
  Every `.exs` file under `<project>/test`, as project-relative paths, for
  `has_test_file_in?/2`. One directory walk.
  """
  @spec test_file_index(String.t()) :: MapSet.t(String.t())
  def test_file_index(project_path) do
    project_path
    |> Path.join("test/**/*.exs")
    |> Path.wildcard()
    |> MapSet.new(&Path.relative_to(&1, project_path))
  end

  @doc """
  Whether a source file has a test file in a precomputed
  `test_file_index/1`, by four strategies, without touching the file system:
  the exact mirror (`lib/foo/bar.ex` → `test/foo/bar_test.exs`), a variant
  (`test/foo/bar_*_test.exs`), a subfolder (`test/foo/bar/*_test.exs`) and
  anywhere in the tree (`test/**/bar_*test.exs`).
  """
  @spec has_test_file_in?(String.t(), MapSet.t(String.t())) :: boolean()
  def has_test_file_in?(source_path, index) do
    rel =
      case Regex.run(~r"(lib/.+)$", source_path) do
        [_, match] -> match
        nil -> source_path
      end

    base = Path.basename(rel, ".ex")
    test_dir = rel |> String.replace_prefix("lib/", "test/") |> Path.dirname()

    exact =
      rel |> String.replace_prefix("lib/", "test/") |> String.replace_suffix(".ex", "_test.exs")

    MapSet.member?(index, exact) or
      Enum.any?(index, fn test_path ->
        dir = Path.dirname(test_path)
        name = Path.basename(test_path)

        # 2: test/foo/bar_*_test.exs   3: test/foo/bar/*_test.exs
        # 4: test/**/bar_*test.exs
        (dir == test_dir and glob_match?(name, base <> "_", "_test.exs")) or
          (dir == Path.join(test_dir, base) and String.ends_with?(name, "_test.exs")) or
          glob_match?(name, base <> "_", "test.exs")
      end)
  end

  # `prefix*suffix` with non-overlapping prefix and suffix.
  defp glob_match?(name, prefix, suffix) do
    byte_size(name) >= byte_size(prefix) + byte_size(suffix) and
      String.starts_with?(name, prefix) and String.ends_with?(name, suffix)
  end

  @doc """
  Find the test file path for a source file, using broad detection.

  Returns the relative test path (e.g. `"test/foo/bar_test.exs"`) or nil.
  Same strategies as `has_test_file_in?/2`, against the file system.
  """
  @spec find_test_file(String.t(), String.t()) :: String.t() | nil
  def find_test_file(source_path, project_path) do
    rel =
      case Regex.run(~r"(lib/.+)$", source_path) do
        [_, match] -> match
        nil -> source_path
      end

    base = Path.basename(rel, ".ex")
    test_dir = rel |> String.replace_prefix("lib/", "test/") |> Path.dirname()
    abs_test_dir = Path.join(project_path, test_dir)

    # Strategy 1: exact mirror (fast path)
    exact =
      rel |> String.replace_prefix("lib/", "test/") |> String.replace_suffix(".ex", "_test.exs")

    full_exact = Path.join(project_path, exact)

    cond do
      File.exists?(full_exact) ->
        exact

      # Strategy 2: variant glob — test/foo/bar_*_test.exs
      (hits = Path.wildcard(Path.join(abs_test_dir, "#{base}_*_test.exs"))) != [] ->
        Path.relative_to(hd(hits), project_path)

      # Strategy 3: subdirectory glob — test/foo/bar/*_test.exs
      (hits = Path.wildcard(Path.join([abs_test_dir, base, "*_test.exs"]))) != [] ->
        Path.relative_to(hd(hits), project_path)

      # Strategy 4: full tree scan — test/**/bar_*test.exs (catches weird locations)
      (hits = Path.wildcard(Path.join(project_path, "test/**/#{base}_*test.exs"))) != [] ->
        Path.relative_to(hd(hits), project_path)

      true ->
        nil
    end
  end
end
