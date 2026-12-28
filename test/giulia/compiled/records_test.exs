defmodule Giulia.Compiled.RecordsTest do
  @moduledoc """
  Compiles small invented projects with the tracer and reads the records back.

  Protects: the records follow what the compiler resolved (also after a
  single-file change), and the outcome of the compile is never changed by them.
  """

  use ExUnit.Case, async: true

  alias Giulia.Compiled.Records

  @moduletag timeout: 120_000

  setup do
    root = Path.join(System.tmp_dir!(), "giulia_records_#{System.unique_integer([:positive])}")
    project = Path.join(root, "project")
    File.mkdir_p!(Path.join(project, "lib"))
    on_exit(fn -> File.rm_rf!(root) end)

    write(project, "mix.exs", """
    defmodule Shop.MixProject do
      use Mix.Project
      def project, do: [app: :shop, version: "0.1.0"]
    end
    """)

    %{project: project, build: Path.join(root, "build")}
  end

  defp write(project, file, content), do: File.write!(Path.join(project, file), content)

  defp compile(%{project: project, build: build}) do
    env = [{"MIX_ENV", "test"}, {"MIX_BUILD_PATH", build}, {"MIX_DEPS_PATH", build <> "_deps"}]
    Records.mix_compile(project, build, env)
  end

  defp records!(ctx) do
    {:ok, records} = Records.load(ctx.build)
    records
  end

  defp refs(records) do
    for {_file, %{modules: modules}} <- records.files,
        %{refs: refs} <- modules,
        {kind, from, target, _line} <- refs,
        do: {kind, from, target}
  end

  defp events(records, file) do
    {_path, record} = Enum.find(records.files, fn {path, _} -> Path.basename(path) == file end)
    Enum.map(record.events, fn {kind, m, f, a, _, _, _} -> {kind, m, f, a} end)
  end

  defp plain_modules(records),
    do: Map.new(records.files, fn {file, r} -> {file, {r.sha, r.events, r.modules}} end)

  test "calls, literals, behaviours and default arguments are read from the compile", ctx do
    write(ctx.project, "lib/cart.ex", """
    defmodule Shop.Cart do
      @behaviour Shop.Store
      alias Shop.Price, as: P

      @spec total(Shop.Item.t(), number()) :: number()
      def total(items, rate \\\\ 1), do: P.sum(items) * rate
      def fetch(id), do: id
      def jobs, do: [{Shop.Price, :sum, [[]]}, {Shop.Price, :sum}]
    end
    """)

    write(ctx.project, "lib/price.ex", """
    defmodule Shop.Price do
      def sum(items), do: Enum.sum(items)
    end

    defmodule Shop.Item do
      @type t :: list()
    end

    defmodule Shop.Store do
      @callback fetch(term()) :: term()
    end
    """)

    assert {_output, 0} = compile(ctx)
    records = records!(ctx)
    refs = refs(records)

    assert {:call, {"Shop.Cart", "total", 2}, {"Shop.Price", "sum", 1}} in refs
    assert {:mfa, {"Shop.Cart", "jobs", 0}, {"Shop.Price", "sum", 1}} in refs
    assert {:mf, {"Shop.Cart", "jobs", 0}, {"Shop.Price", "sum", :any}} in refs

    assert {:type, {"Shop.Cart", "", 0}, "Shop.Item"} in refs

    cart = Enum.find_value(records.files, fn {f, r} -> f =~ "cart.ex" && hd(r.modules) end)
    assert cart.behaviours == [Shop.Store]
    assert cart.wrappers == %{{"Shop.Cart", "total", 1} => {"Shop.Cart", "total", 2}}

    assert Giulia.Compiled.BeamReader.callbacks(Shop.Store, records.ebin_dirs) == [{"fetch", 1}]
    assert {"handle_call", 3} in Giulia.Compiled.BeamReader.callbacks(GenServer, [])
    assert Giulia.Compiled.BeamReader.callbacks(Inspect, []) == [{"inspect", 2}]
    assert Giulia.Compiled.BeamReader.callbacks(Shop.Missing, records.ebin_dirs) == :unknown
  end

  # A macro call leaves nothing in the compiled module.
  test "macros and calls of a module body are recorded by the tracer", ctx do
    write(ctx.project, "lib/dsl.ex", """
    defmodule Shop.Dsl do
      defmacro twice(x), do: quote(do: unquote(x) * 2)
      def names, do: [:a, :b]
    end
    """)

    write(ctx.project, "lib/user.ex", """
    defmodule Shop.User do
      import Shop.Dsl
      for name <- Shop.Dsl.names(), do: def(unquote(name)(), do: unquote(name))
      def four, do: twice(2)
    end
    """)

    assert {_output, 0} = compile(ctx)
    events = events(records!(ctx), "user.ex")
    assert {:imported_macro, Shop.Dsl, :twice, 1} in events
    assert {:remote_function, Shop.Dsl, :names, 0} in events
  end

  # Criterion 5 of docs/plans/compiled-call-records.md, on a small project.
  test "code kept at its macro's location has a line of the file that uses it", ctx do
    write(ctx.project, "lib/kept.ex", """
    defmodule Shop.Kept do
      #{String.duplicate("\n", 60)}
      defmacro __using__(_opts) do
        quote location: :keep do
          def tidy(text) do
            Enum.map([text], fn t -> String.trim(t) end)
          end
        end
      end
    end
    """)

    write(ctx.project, "lib/user.ex", """
    defmodule Shop.User do
      use Shop.Kept

      def own(text), do: String.length(text)
    end
    """)

    assert {_output, 0} = compile(ctx)
    {_path, record} = Enum.find(records!(ctx).files, fn {path, _} -> path =~ "user.ex" end)

    lines = for {_, m, f, _, _, _, line} <- record.events, m in [String, Enum], f, do: {f, line}
    assert Enum.sort(lines) == [length: 4, map: 2, trim: 2]
  end

  test "records after single-file changes equal those of one full compile", ctx do
    write(ctx.project, "lib/a.ex", "defmodule Shop.A do\n  def a, do: Shop.B.b()\nend\n")
    write(ctx.project, "lib/b.ex", "defmodule Shop.B do\n  def b, do: 1\nend\n")
    write(ctx.project, "lib/gone.ex", "defmodule Shop.Gone do\n  def g, do: Shop.B.b()\nend\n")
    assert {_output, 0} = compile(ctx)

    write(
      ctx.project,
      "lib/b.ex",
      "defmodule Shop.B do\n  def b, do: c()\n  def c, do: 22\nend\n"
    )

    assert {_output, 0} = compile(ctx)
    File.rm!(Path.join(ctx.project, "lib/gone.ex"))
    assert {_output, 0} = compile(ctx)
    after_changes = plain_modules(records!(ctx))

    File.rm_rf!(ctx.build)
    assert {_output, 0} = compile(ctx)
    assert after_changes == plain_modules(records!(ctx))
    assert map_size(after_changes) == 2
  end

  # A build made before the records existed traces nothing when it is current.
  test "a build without records is compiled in full once", ctx do
    write(ctx.project, "lib/a.ex", "defmodule Shop.A do\n  def a, do: b()\n  def b, do: 1\nend\n")
    assert {_output, 0} = compile(ctx)
    File.rm_rf!(Path.join(ctx.build, "call_records"))

    assert {_output, 0} = compile(ctx)
    assert {:local_function, Shop.A, :b, 0} in events(records!(ctx), "a.ex")
  end

  test "a failed compile is reported and leaves the stored records as they were", ctx do
    write(ctx.project, "lib/a.ex", "defmodule Shop.A do\n  def a, do: 1\nend\n")
    assert {_output, 0} = compile(ctx)
    before = records!(ctx)

    write(ctx.project, "lib/a.ex", "defmodule Shop.A do\n  def a, do:\n")
    assert {output, exit_code} = compile(ctx)
    assert exit_code != 0
    assert output =~ "lib/a.ex"
    assert records!(ctx) == before
  end

  test "a module without debug information is listed as unreadable", ctx do
    write(ctx.project, "lib/a.ex", """
    defmodule Shop.A do
      @compile {:debug_info, false}
      def a, do: 1
    end
    """)

    write(ctx.project, "mix.exs", """
    defmodule Shop.MixProject do
      use Mix.Project
      def project, do: [app: :shop, version: "0.1.0", elixirc_options: [debug_info: false]]
    end
    """)

    assert {_output, 0} = compile(ctx)
    assert [%{module: "Shop.A"}] = records!(ctx).unreadable
  end

  test "a project with no source files compiles and has no files", ctx do
    assert {_output, 0} = compile(ctx)
    assert records!(ctx).files == %{}
  end

  # Protects the audit: records are not read beside a lock file they were not
  # made with.
  test "the records hold the hash of the lock file of the last compile", ctx do
    assert {_output, 0} = compile(ctx)
    assert records!(ctx).lock == nil

    write(ctx.project, "mix.lock", "%{}")
    assert Records.lock_hash(ctx.project) != nil
    assert {_output, 0} = compile(ctx)
    assert records!(ctx).lock == Records.lock_hash(ctx.project)
  end

  test "records of another version, or none, are not returned", ctx do
    assert Records.load(ctx.build) == {:error, :none}
    File.mkdir_p!(Path.join(ctx.build, "call_records"))
    old = :erlang.term_to_binary(%{version: 0})
    File.write!(Path.join(ctx.build, "call_records/records.etf"), old)
    assert Records.load(ctx.build) == {:error, :other_version}
  end

  # Both applications of an umbrella are the project's own code.
  test "all applications of an umbrella are read", ctx do
    write(ctx.project, "mix.exs", """
    defmodule Shop.MixProject do
      use Mix.Project
      def project, do: [apps_path: "apps", version: "0.1.0"]
    end
    """)

    for {app, module, body} <- [{"one", "One", "1"}, {"two", "Two", "One.f()"}] do
      dir = Path.join(ctx.project, "apps/#{app}")
      File.mkdir_p!(Path.join(dir, "lib"))
      deps = if app == "two", do: "[{:one, in_umbrella: true}]", else: "[]"

      File.write!(Path.join(dir, "mix.exs"), """
      defmodule #{module}.MixProject do
        use Mix.Project
        def project, do: [app: :#{app}, version: "0.1.0", deps: #{deps}]
      end
      """)

      File.write!(
        Path.join(dir, "lib/#{app}.ex"),
        "defmodule #{module} do\n  def f, do: #{body}\nend\n"
      )
    end

    assert {_output, 0} = compile(ctx)
    assert {:call, {"Two", "f", 0}, {"One", "f", 0}} in refs(records!(ctx))
  end
end
