defmodule Giulia.Knowledge.UndefinedCalls.DependenciesTest do
  @moduledoc """
  Dependency modules read from source: a `use` or `import` of a module in
  the project's dependency folder resolves through what the dependency's
  source defines and injects. What cannot be read statically, or is not
  found, stays unverified with its cause; without a dependency folder,
  results are exactly as before.
  """
  use ExUnit.Case, async: true

  alias Giulia.Knowledge.UndefinedCalls
  alias Giulia.Knowledge.UndefinedCalls.Dependencies

  @moduletag :tmp_dir

  @router """
  defmodule MyDep.Router do
    defmacro __using__(_opts) do
      quote do
        import MyDep.Router
        use MyDep.Builder
        @before_compile MyDep.Router
      end
    end

    defmacro get(path, target, opts \\\\ []), do: {path, target, opts}

    defmacro __before_compile__(_env) do
      quote do
        def match(conn, _path), do: conn
      end
    end
  end
  """

  @builder """
  defmodule MyDep.Builder do
    defmacro __using__(_opts) do
      quote do
        def init(opts), do: opts
        def call(conn, _opts), do: conn
      end
    end
  end
  """

  @others """
  defmodule MyDep.Helpers do
    def helper(x), do: x
    defp hidden(x), do: x
    def uses_hidden(x), do: hidden(x)
  end

  defmodule MyDep.Props do
    defmacro __using__(_opts) do
      quote do
        import unquote(__MODULE__)
      end
    end

    defmacro gen(clauses, opts \\\\ []), do: {clauses, opts}
    defmacro check(clauses, body), do: {clauses, body}
    def wrap(x), do: x
  end

  defmodule MyDep.Opaque do
    defmacro __using__(opts), do: build(opts)
    defp build(_opts), do: nil
  end

  defmodule MyDep.CycleA do
    defmacro __using__(_opts) do
      quote do
        use MyDep.CycleB
        def from_a, do: :a
      end
    end
  end

  defmodule MyDep.CycleB do
    defmacro __using__(_opts) do
      quote do
        use MyDep.CycleA
        def from_b, do: :b
      end
    end
  end
  """

  setup %{tmp_dir: dir} do
    deps = Path.join(dir, "deps")

    for {name, source} <- [
          {"my_dep/lib/my_dep/router.ex", @router},
          {"my_dep/lib/my_dep/builder.ex", @builder},
          {"my_dep/lib/my_dep/others.ex", @others}
        ] do
      path = Path.join(deps, name)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, source)
    end

    %{deps: deps}
  end

  defp check(files, deps), do: UndefinedCalls.check_sources(files, deps_root: deps)
  defp calls(report), do: Enum.map(report.findings, & &1.call)
  defp reasons(report), do: Map.new(report.unverified, &{&1.reason, &1})

  @app_router {"lib/app/router.ex",
               """
               defmodule App.Router do
                 use MyDep.Router

                 get "/x", App.Controller
                 get "/y", App.Controller, as: :y

                 def go, do: init([])
                 def go2, do: call(:conn, [])
                 def go3, do: match(:conn, "/x")
                 def bad, do: not_in_router(1)
               end
               """}

  # Protects: a dependency's `use` injects what its __using__ quote
  # defines and imports, nested `use` and `@before_compile` included; only
  # a call nothing defines is a finding.
  test "a dependency use resolves imported macros, injected and hooked functions", %{deps: deps} do
    report = check([@app_router], deps)

    assert calls(report) == ["not_in_router/1"]
    assert report.calls_unverified == 0
  end

  # Protects: a remote call into a project module whose functions come
  # from a dependency's `use` resolves (the generated Endpoint.init/1 case).
  test "a remote call to a function injected by a dependency use resolves", %{deps: deps} do
    report =
      check(
        [
          @app_router,
          {"test/app/router_test.exs",
           """
           defmodule App.RouterTest do
             def opts, do: App.Router.init([])
             def wrong, do: App.Router.init([], :extra)
           end
           """}
        ],
        deps
      )

    assert "App.Router.init/2" in calls(report)
    refute "App.Router.init/1" in calls(report)
  end

  test "an import of a dependency module checks its public functions", %{deps: deps} do
    report =
      check(
        [
          {"lib/app/m.ex",
           """
           defmodule App.M do
             import MyDep.Helpers

             def a, do: helper(1)
             def b, do: hidden(1)
             def c, do: nope(1)
           end
           """}
        ],
        deps
      )

    assert Enum.sort(calls(report)) == ["hidden/1", "nope/1"]
    assert report.calls_unverified == 0
  end

  # Protects: a __using__ without a quote cannot be read statically; its
  # calls stay unverified with the `use` cause, never a finding.
  test "a dependency __using__ without a quote stays a gap", %{deps: deps} do
    report =
      check(
        [
          {"lib/app/m.ex",
           """
           defmodule App.M do
             use MyDep.Opaque
             def a, do: injected(1)
           end
           """}
        ],
        deps
      )

    assert calls(report) == []
    assert %{only_cause: 1} = reasons(report)["use MyDep.Opaque"]
  end

  test "a dependency module not found in the dependency source stays a gap", %{deps: deps} do
    report =
      check(
        [
          {"lib/app/m.ex",
           """
           defmodule App.M do
             use Missing.Dep
             import Missing.Mod
             def a, do: injected(1)
           end
           """}
        ],
        deps
      )

    assert calls(report) == []
    assert Map.has_key?(reasons(report), "use Missing.Dep")
    assert Map.has_key?(reasons(report), "import Missing.Mod")
  end

  test "dependency modules that use each other terminate", %{deps: deps} do
    report =
      check(
        [
          {"lib/app/m.ex",
           """
           defmodule App.M do
             use MyDep.CycleA
             def a, do: {from_a(), from_b(), absent()}
           end
           """}
        ],
        deps
      )

    assert calls(report) == ["absent/0"]
  end

  # Protects: with no dependency folder, results are exactly as before.
  test "without a dependency folder a dependency use stays a gap", %{deps: deps} do
    with_deps = check([@app_router], deps)
    without = UndefinedCalls.check_sources([@app_router])
    nil_root = check([@app_router], nil)

    assert calls(without) == []
    assert Map.has_key?(reasons(without), "use MyDep.Router")
    assert without == nil_root
    refute with_deps == without
  end

  # Protects: a project module shadows a dependency module of the same
  # name; the project's definition is the one checked.
  test "a project module of the same name wins over the dependency", %{deps: deps} do
    report =
      check(
        [
          {"lib/my_dep/helpers.ex",
           """
           defmodule MyDep.Helpers do
             def only_in_project(x), do: x
           end
           """},
          {"lib/app/m.ex",
           """
           defmodule App.M do
             import MyDep.Helpers
             def a, do: only_in_project(1)
             def b, do: helper(1)
           end
           """}
        ],
        deps
      )

    assert calls(report) == ["helper/1"]
  end

  # Protects: a dependency macro may take its arguments as syntax
  # (`gen all x <- ...`); a call inside them, at any depth, is unverified
  # with the macro named, never a finding.
  test "calls inside a dependency macro's arguments are unverified", %{deps: deps} do
    report =
      check(
        [
          {"test/app/prop_test.exs",
           """
           defmodule App.PropTest do
             use MyDep.Props

             def g, do: gen all(x <- source(), nested(x))
             def c, do: check(all(x <- source()), do: x)
             def r, do: MyDep.Props.gen(all(y <- source()))
             def source, do: [1]
           end
           """}
        ],
        deps
      )

    assert calls(report) == []
    assert %{calls: 3} = reasons(report)["dependency_macro_argument MyDep.Props.gen/1"]
    assert %{calls: 1} = reasons(report)["dependency_macro_argument MyDep.Props.check/2"]
  end

  # Protects: only macros hide their arguments. A dependency *function*
  # evaluates its arguments, so an undefined call inside them is a finding.
  test "calls inside a dependency function's arguments are still checked", %{deps: deps} do
    report =
      check(
        [
          {"lib/app/m.ex",
           """
           defmodule App.M do
             use MyDep.Props
             def a, do: wrap(missing(1))
           end
           """}
        ],
        deps
      )

    assert calls(report) == ["missing/1"]
  end

  # Protects: Elixir/OTP macros are unaffected; a missing call inside
  # `test` is still a finding when a dependency folder is given.
  test "a missing call inside an ExUnit test block is still a finding", %{deps: deps} do
    report =
      check(
        [
          {"test/app/m_test.exs",
           """
           defmodule App.MTest do
             use ExUnit.Case
             test "x" do
               assert missing_helper(1)
             end
           end
           """}
        ],
        deps
      )

    assert calls(report) == ["missing_helper/1"]
  end

  # Protects: a local definition shadows an imported dependency macro of
  # the same name; calls inside it are checked.
  test "a local function named like a dependency macro does not hide its arguments",
       %{deps: deps} do
    report =
      check(
        [
          {"lib/app/m.ex",
           """
           defmodule App.M do
             use MyDep.Props
             def a, do: gen(missing(1))
             defp gen(x), do: x
           end
           """}
        ],
        deps
      )

    assert calls(report) == ["missing/1"]
  end

  describe "root/1" do
    test "is nil when neither dependency folder exists", %{tmp_dir: dir} do
      assert Dependencies.root(Path.join(dir, "no_project")) == nil
    end

    test "falls back to the project's own deps folder", %{tmp_dir: dir} do
      project = Path.join(dir, "proj")
      File.mkdir_p!(Path.join(project, "deps"))
      assert Dependencies.root(project) == Path.join(project, "deps")
    end
  end

  describe "load/3" do
    test "an empty list or a nil root loads nothing", %{deps: deps} do
      empty = %{facts: %{}, definitions: %{}, macros: %{}}
      assert Dependencies.load([], deps, fn _ -> :error end) == empty
      assert Dependencies.load(["MyDep.Helpers"], nil, fn _ -> :error end) == empty
    end

    test "a file that does not parse is skipped", %{deps: deps} do
      File.write!(Path.join(deps, "my_dep/lib/my_dep/broken.ex"), "defmodule MyDep.Broken do\n")

      report =
        check(
          [
            {"lib/app/m.ex",
             """
             defmodule App.M do
               import MyDep.Broken
               def a, do: f(1)
             end
             """}
          ],
          deps
        )

      assert Map.has_key?(reasons(report), "import MyDep.Broken")
    end
  end
end
