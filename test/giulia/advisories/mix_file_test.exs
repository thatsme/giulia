Code.require_file("../../support/audited_project.exs", __DIR__)

defmodule Giulia.Advisories.MixFileTest do
  @moduledoc "Path dependencies are found without running mix.exs, or the file is named as unread."
  use ExUnit.Case, async: true

  import Giulia.Test.AuditedProject, only: [write_mix: 2, write_mix: 3]

  alias Giulia.Advisories.MixFile

  @moduletag :tmp_dir

  defp found(dir) do
    %{dependencies: dependencies, unread: unread} = MixFile.read(dir)
    paths = for %{path: path} = found when path != nil <- dependencies, do: found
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
             MixFile.read(dir)

    marker = Path.join(dir, "ran")
    write_mix(dir, "[]", "x: File.write!(#{inspect(marker)}, \"\"), ")
    assert found(dir) == {[], []}
    refute File.exists?(marker)

    File.write!(Path.join(dir, "mix.exs"), "defmodule (")
    assert %{unread: [%{reason: "syntax error" <> _}]} = MixFile.read(dir)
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

  test "says for which environments a dependency is, and whether it is optional", context do
    write_mix(context.tmp_dir, """
    [
      {:all, "~> 1.0"},
      {:one, "~> 1.0", only: :test},
      {:some, only: [:dev, :test], git: "https://example.com/some.git"},
      {:maybe, "~> 1.0", optional: true},
      {:computed, "~> 1.0", only: envs()}
    ]
    """)

    assert %{dependencies: dependencies, unread: []} = MixFile.read(context.tmp_dir)

    assert Enum.map(dependencies, &{&1.app, &1.only, &1.optional}) == [
             {"all", nil, false},
             {"computed", :unknown, false},
             {"maybe", nil, true},
             {"one", ["test"], false},
             {"some", ["dev", "test"], false}
           ]
  end

  test "what can be read of a list is kept beside the file that is unread", %{tmp_dir: dir} do
    write_mix(dir, ~s|[{:a, "~> 1.0"}, {:b, version()}] ++ Enum.map([], & &1)|)

    assert %{dependencies: [%{app: "a"}, %{app: "b", only: :unknown}], unread: [_]} =
             MixFile.read(dir)
  end

  test "names the path dependency that declares another one", %{tmp_dir: dir} do
    write_mix(dir, ~s|[{:x, path: "vendor/x"}, {:out, path: "../out"}]|)
    write_mix(Path.join(dir, "vendor/x"), ~s|[{:y, "~> 1.0"}]|)

    assert %{dependencies: dependencies, files: ["mix.exs", "vendor/x/mix.exs"]} =
             MixFile.read(dir)

    assert Enum.map(dependencies, &{&1.app, &1.from, &1.followed}) ==
             [{"out", nil, false}, {"x", nil, true}, {"y", "x", false}]
  end
end
