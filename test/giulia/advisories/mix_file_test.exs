Code.require_file("../../support/audited_project.exs", __DIR__)

defmodule Giulia.Advisories.MixFileTest do
  @moduledoc "Path dependencies are found without running mix.exs, or the file is named as unread."
  use ExUnit.Case, async: true

  import Giulia.Test.AuditedProject, only: [write_mix: 2, write_mix: 3]

  alias Giulia.Advisories.MixFile

  @moduletag :tmp_dir

  defp found(dir) do
    %{paths: paths, unread: unread} = MixFile.path_dependencies(dir)
    {Enum.map(paths, &{&1.app, &1.path, &1.file}), Enum.map(unread, & &1.file)}
  end

  test "finds path dependencies in every form of a dependency", %{tmp_dir: dir} do
    write_mix(dir, """
    [
      {:hex, "~> 1.0"},
      {:git, git: "https://example.com/x.git"},
      {:only, "~> 1.0", only: Mix.env(), runtime: false},
      {:a, path: "../a"},
      {:b, "~> 1.0", path: "../b", only: [:dev, :test]}
    ] ++ more()
    end

    defp more() do
      _ignored = 1
      [{:c, path: "../c"}]
    """)

    assert found(dir) ==
             {[{"a", "../a", "mix.exs"}, {"b", "../b", "mix.exs"}, {"c", "../c", "mix.exs"}], []}
  end

  test "a list that is computed is unread, never empty", %{tmp_dir: dir} do
    for deps <- [
          "if true, do: [], else: []",
          "Enum.map([], & &1)",
          "[] ++ missing()",
          "deps()",
          "[dep(:a)]",
          "[{:a, options()}]",
          ~s|[{:a, path: System.get_env("A")}]|,
          ~s|[{:a, "~> 1.0", options()}]|
        ] do
      write_mix(dir, deps)
      assert {[], ["mix.exs"]} = found(dir), deps
    end
  end

  test "a missing or broken file is unread, and code in it does not run", %{tmp_dir: dir} do
    assert %{unread: [%{file: "mix.exs", reason: "no such file" <> _}]} =
             MixFile.path_dependencies(dir)

    marker = Path.join(dir, "ran")
    write_mix(dir, "[]", "x: File.write!(#{inspect(marker)}, \"\"), ")
    assert found(dir) == {[], []}
    refute File.exists?(marker)

    File.write!(Path.join(dir, "mix.exs"), "defmodule (")
    assert %{unread: [%{reason: "syntax error" <> _}]} = MixFile.path_dependencies(dir)
  end

  test "umbrella applications are read and are not dependencies themselves", %{tmp_dir: dir} do
    write_mix(dir, "[]", ~s|apps_path: "apps", |)
    write_mix(Path.join(dir, "apps/a"), ~s|[{:b, in_umbrella: true}, {:b2, path: "../b"}]|)
    write_mix(Path.join(dir, "apps/b"), ~s|[{:out, path: "../../../out"}]|)

    assert found(dir) == {[{"out", "../../../out", "apps/b/mix.exs"}], []}
  end

  test "path dependencies inside the project are followed, cycles included", %{tmp_dir: dir} do
    write_mix(dir, ~s|[{:x, path: "vendor/x"}]|)
    write_mix(Path.join(dir, "vendor/x"), ~s|[{:y, path: "../y"}, {:z, path: "../z"}]|)
    write_mix(Path.join(dir, "vendor/y"), ~s|[{:x, path: "../x"}]|)

    assert found(dir) ==
             {[
                {"x", "vendor/x", "mix.exs"},
                {"x", "../x", "vendor/y/mix.exs"},
                {"y", "../y", "vendor/x/mix.exs"},
                {"z", "../z", "vendor/x/mix.exs"}
              ], ["vendor/z/mix.exs"]}
  end
end
