Code.require_file("../../support/audited_project.exs", __DIR__)

defmodule Giulia.Advisories.OriginTest do
  @moduledoc "A package is said to be left over only when every list of dependencies was read."
  use ExUnit.Case, async: true

  import Giulia.Test.AuditedProject, only: [write_mix: 2]

  alias Giulia.Advisories.{MixFile, Origin}

  @moduletag :tmp_dir

  defp hex(app, dependencies \\ []) do
    dependencies =
      Enum.map(dependencies, fn
        {app, :optional} -> %{app: app, package: app, optional: true}
        app -> %{app: app, package: app, optional: false}
      end)

    %{source: :hex, app: app, dependencies: dependencies}
  end

  defp origin(dir, deps, entries, app) do
    write_mix(dir, deps)
    entries |> Origin.new(MixFile.read(dir), [Path.join(dir, "deps")]) |> Origin.of(app)
  end

  test "gives the shortest full path of every direct dependency", %{tmp_dir: dir} do
    deps =
      ~s|[{:phoenix, "~> 1.7"}, {:bandit, "~> 1.0", only: [:dev, :test]}, {:jason, "~> 1.0"}]|

    entries = [
      hex("phoenix", ["phoenix_x", "plug"]),
      hex("phoenix_x", ["plug_y"]),
      hex("plug_y", ["plug_crypto"]),
      hex("bandit", ["plug"]),
      hex("plug", ["plug_crypto"]),
      hex("plug_crypto"),
      hex("jason")
    ]

    assert %{status: "found", direct: false, only: nil, unread: [], paths: paths} =
             origin(dir, deps, entries, "plug_crypto")

    assert paths == [
             %{path: ["bandit", "plug", "plug_crypto"], only: ["dev", "test"]},
             %{path: ["phoenix", "plug", "plug_crypto"], only: nil}
           ]

    assert %{status: "found", direct: true, only: ["dev", "test"], paths: []} =
             origin(dir, deps, entries, "bandit")
  end

  test "an optional dependency brings nothing in", %{tmp_dir: dir} do
    entries = [hex("a", [{"b", :optional}]), hex("b")]

    assert %{status: "not_reached_from_mix_exs", direct: false, paths: []} =
             origin(dir, ~s|[{:a, "~> 1.0"}]|, entries, "b")

    # The project's own optional dependency is fetched.
    assert %{status: "found", direct: true} =
             origin(dir, ~s|[{:b, "~> 1.0", optional: true}]|, entries, "b")
  end

  test "a package that depends on itself in a circle ends", %{tmp_dir: dir} do
    entries = [hex("a", ["b"]), hex("b", ["a", "c"]), hex("c")]

    assert %{paths: [%{path: ["a", "b", "c"]}]} =
             origin(dir, ~s|[{:a, "~> 1.0"}]|, entries, "c")
  end

  test "dependencies of a Git package come from its fetched mix.exs", %{tmp_dir: dir} do
    entries = [%{source: :git, app: "forked", dependencies: :unknown}, hex("leaky"), hex("other")]
    deps = ~s|[{:forked, github: "acme/forked"}]|

    # Not fetched: nothing can be said about a package that no path reaches.
    assert %{status: "unknown", direct: false, unread: ["forked"]} =
             origin(dir, deps, entries, "leaky")

    write_mix(Path.join(dir, "deps/forked"), """
    [{:leaky, "~> 1.0"}, {:other, "~> 1.0", only: :test}]
    """)

    assert %{status: "found", paths: [%{path: ["forked", "leaky"]}], unread: []} =
             origin(dir, deps, entries, "leaky")

    # A dependency for the tests of `forked` is not fetched for its users.
    assert %{status: "not_reached_from_mix_exs"} = origin(dir, deps, entries, "other")
  end

  test "unknown when a list is computed or a path dependency lies outside", %{tmp_dir: dir} do
    entries = [hex("leaky")]

    assert %{status: "unknown", direct: :unknown, unread: ["mix.exs"]} =
             origin(dir, "Enum.map([], & &1)", entries, "leaky")

    assert %{status: "found", direct: true, unread: ["mix.exs"]} =
             origin(dir, ~s|[{:leaky, "~> 1.0"}, helper()]|, entries, "leaky")

    assert %{status: "unknown", direct: false, unread: ["local"]} =
             origin(dir, ~s|[{:local, path: "../local"}]|, entries, "leaky")

    old = [%{source: :hex, app: "old", dependencies: :unknown}, hex("leaky")]

    assert %{status: "unknown", unread: ["old"]} =
             origin(dir, ~s|[{:old, "~> 1.0"}]|, old, "leaky")

    assert %{status: "not_reached_from_mix_exs", direct: false} =
             origin(dir, "[]", entries, "leaky")

    assert %{status: "not_reached_from_mix_exs"} = origin(dir, "[]", [], "nothing")
  end

  test "a path dependency in the project folder is part of the path", %{tmp_dir: dir} do
    write_mix(Path.join(dir, "vendor/x"), ~s|[{:leaky, "~> 1.0"}, {:tool, "~> 1.0", only: :dev}]|)
    deps = ~s|[{:x, path: "vendor/x"}]|
    entries = [hex("leaky"), hex("tool")]

    assert %{direct: false, paths: [%{path: ["x", "leaky"]}], unread: []} =
             origin(dir, deps, entries, "leaky")

    assert %{status: "not_reached_from_mix_exs"} = origin(dir, deps, entries, "tool")
  end
end
