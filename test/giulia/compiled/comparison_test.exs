defmodule Giulia.Compiled.ComparisonTest do
  @moduledoc """
  Compiles one invented shop and compares its two graphs.

  Protects: a difference is counted under a rule only where the rule's
  specification applies, and as unexplained otherwise.
  """

  use ExUnit.Case, async: true

  alias Giulia.Compiled.{CallbackCheck, Comparison, Records}
  alias Giulia.Context.{Indexer, Store}

  @moduletag timeout: 120_000

  @files %{
    "mix.exs" => """
    defmodule Shop.MixProject do
      use Mix.Project
      def project, do: [app: :shop, version: "0.1.0"]
    end
    """,
    "lib/cart.ex" => """
    defmodule Shop.Cart do
      @behaviour Shop.Storage
      alias Shop.{Price, Tax}

      @spec total(Shop.Item.t()) :: number()
      def total(item), do: Price.of(item) + Tax.of(item)

      def fetch(id), do: id
      def countdown(0), do: 0
      def countdown(n), do: countdown(n - 1)
      def limit, do: 3
      def job, do: {Shop.Price, :nightly, [1]}
      def reload, do: 4
      def names, do: [:limit]
      def size(cart), do: cart
      def helper(x), do: x
    end
    """,
    "lib/price.ex" => """
    defmodule Shop.Price do
      def of(item, rate \\\\ 1), do: size(item) * rate
      def size(item), do: item
      def nightly(day), do: day
    end
    """,
    "lib/tax.ex" => "defmodule Shop.Tax do\n  def of(item), do: item\nend\n",
    "lib/item.ex" => "defmodule Shop.Item do\n  @type t :: number()\nend\n",
    "lib/storage.ex" => """
    defmodule Shop.Storage do
      @callback fetch(term()) :: term()
    end
    """,
    "lib/dsl.ex" => """
    defmodule Shop.Dsl do
      def paths, do: [:a]

      def shared do
        quote do
          def all, do: Shop.Dsl.paths()
        end
      end

      defmacro __using__(_opts), do: shared()

      # Like a router's dashboard route, mounted in dev only.
      defmacro dev_page(module) do
        if Mix.env() == :dev do
          quote do: def(__routes__, do: [{unquote(module), :metrics}])
        end
      end
    end
    """,
    "lib/user.ex" => "defmodule Shop.User do\n  use Shop.Dsl\n  def me, do: all()\nend\n",
    "lib/router.ex" => """
    defmodule Shop.Router do
      require Shop.Dsl
      Shop.Dsl.dev_page(Shop.Panel)
    end
    """,
    "lib/panel.ex" => "defmodule Shop.Panel do\n  def metrics, do: []\nend\n",
    "lib/release.ex" => """
    defmodule Shop.Release do
      def migrate, do: 5
      def undo, do: 6
    end
    """,
    "docker-compose.yml" => "command: bin/shop eval 'Release.migrate()'\n# Release.undone\n",
    "lib/supervisor.ex" => """
    defmodule Shop.Supervisor do
      use Supervisor
      def start_link(arg), do: Supervisor.start_link(__MODULE__, arg)
      def init(_arg), do: Supervisor.init([Shop.Clock], strategy: :one_for_one)
    end
    """,
    "lib/clock.ex" => """
    defmodule Shop.Clock do
      use GenServer
      def start_link(arg), do: GenServer.start_link(__MODULE__, arg)
      def init(arg), do: {:ok, arg}
    end
    """,
    "lib/job.ex" => """
    defmodule Shop.Job do
      use GenServer
      def run(arg), do: DynamicSupervisor.start_child(Shop.Jobs, {__MODULE__, arg})
      def start_link(arg), do: GenServer.start_link(__MODULE__, arg)
      def init(arg), do: {:ok, arg}
    end
    """,
    "lib/idle.ex" => """
    defmodule Shop.Idle do
      use GenServer
      def start_link(arg), do: GenServer.start_link(__MODULE__, arg)
      def init(arg), do: {:ok, arg}
    end
    """,
    "lib/registry.ex" => """
    defmodule Shop.Registry do
      def modules, do: %{idle: Shop.Idle}
    end
    """,
    "lib/console.ex" => """
    defmodule Shop.Console do
      @dead_code_ignore true
      def by_name_at_run_time, do: @dead_code_ignore
    end
    """,
    "start.sh" => "bin/shop eval \"Shop.Cart.reload\"\n",
    "test/cart_test.exs" => """
    defmodule Shop.CartTest do
      use ExUnit.Case
      test "helper", do: assert Shop.Cart.helper(1) == 1
    end
    """
  }

  setup_all do
    root = Path.join(System.tmp_dir!(), "giulia_cmp_#{System.unique_integer([:positive])}")
    project = Path.join(root, "project")

    for {file, content} <- @files do
      path = Path.join(project, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
    end

    on_exit(fn ->
      File.rm_rf!(root)
      Store.clear_asts(project)
    end)

    [records, dev] = for env <- ["test", "dev"], do: compile(project, env)

    asts =
      for file <- Path.wildcard(project <> "/{lib,test}/**/*.{ex,exs}"), into: %{} do
        {:ok, data} = Giulia.AST.Processor.analyze_file(file)
        Store.put_ast(project, file, data)
        {file, data}
      end

    graph = Giulia.Knowledge.Builder.build_graph(asts)
    %{project: project, asts: asts, graph: graph, records: records, dev: dev}
  end

  # In the folders the daemon itself compiles a project into.
  defp compile(project, env) do
    build = Indexer.giulia_build_path(project, env)
    on_exit(fn -> File.rm_rf!(build) end)

    env = [
      {"MIX_ENV", env},
      {"MIX_BUILD_PATH", build},
      {"MIX_DEPS_PATH", Indexer.giulia_deps_path(project)}
    ]

    {_output, 0} = Records.mix_compile(project, build, env)
    {:ok, records} = Records.load(build)
    records
  end

  defp compare(ctx, opts \\ [names: true], graph \\ nil) do
    environments = [{"test", ctx.records}, {"dev", ctx.dev}]
    Comparison.compare(ctx.project, graph || ctx.graph, ctx.asts, environments, opts)
  end

  defp rule_of(groups, from, to) do
    Enum.find_value(groups, fn {rule, edges} ->
      Enum.any?(edges, &(&1.from == from and &1.to == to)) && rule
    end)
  end

  defp places(comparison, function) do
    Enum.find_value(comparison.dead_code.not_determined, fn entry ->
      entry.function == function && entry.places
    end)
  end

  defp dead_rule(comparison, function) do
    Enum.find_value(comparison.dead_code.newly_reported, fn {rule, functions} ->
      function in functions && rule
    end)
  end

  test "edges between functions are assigned to the rule that gives them", ctx do
    %{functions: functions} = compare(ctx)

    assert rule_of(functions.missing, "Shop.Dsl.shared/0", "Shop.Dsl.paths/0") == :quoted_code
    refute is_map_key(functions.missing, :unexplained)
    refute is_map_key(functions.added, :unexplained)
  end

  # An edge a rule derived is no proof of that rule.
  test "added edges no resolved call supports are inferred, not explained", ctx do
    comparison = compare(ctx)
    %{added: added, inferred: inferred} = comparison.functions
    assert rule_of(inferred, "Shop.Storage", "Shop.Cart.fetch/1") == "callback"
    assert rule_of(inferred, "Shop.Router", "Shop.Panel.metrics/0") == "mf"
    refute rule_of(added, "Shop.Storage", "Shop.Cart.fetch/1")

    kept = comparison.dead_code.kept_by_inferred
    assert %{function: "Shop.Cart.fetch/1", from: ["Shop.Storage"]} in kept["callback"]
    assert %{function: "Shop.Panel.metrics/0", from: ["Shop.Router"]} in kept["mf"]
    refute inspect(kept) =~ "Shop.Price.size"
  end

  # Neither the source nor a template of Shop.Tax names limit/0, and it uses no
  # macro: a reader that recorded such a call would be wrong.
  test "an added edge whose call the caller's source does not show is unexplained", ctx do
    call = {:remote_function, Shop.Cart, :limit, 0, Shop.Tax, {:of, 1}, 2}
    {file, record} = Enum.find(ctx.records.files, fn {file, _} -> file =~ "tax.ex" end)
    files = Map.put(ctx.records.files, file, %{record | events: [call | record.events]})
    comparison = compare(%{ctx | records: %{ctx.records | files: files}})

    assert [%{from: "Shop.Tax.of/1", to: "Shop.Cart.limit/0"}] =
             comparison.functions.added.unexplained
  end

  # The route exists in dev alone; today's graph reads it from the source.
  test "a function only a dev route uses is never explained dead code", ctx do
    label = [label: {:calls, :live_dashboard}]
    graph = Graph.add_edge(ctx.graph, "Shop.Router", "Shop.Panel.metrics/0", label)
    test_only = [{"test", ctx.records}]
    comparison = Comparison.compare(ctx.project, graph, ctx.asts, test_only, names: true)

    refute dead_rule(comparison, "Shop.Panel.metrics/0")
    assert ["lib/dsl.ex:" <> _line] = places(comparison, "Shop.Panel.metrics/0")
    refute places(compare(ctx, [names: true], graph), "Shop.Panel.metrics/0")
  end

  # The atom may reach apply/3 at run time: neither dead nor explained.
  test "a function whose name occurs only as an atom is not determined", ctx do
    comparison = compare(ctx)
    line = @files["lib/cart.ex"] |> String.split("\n") |> Enum.find_index(&(&1 =~ "[:limit]"))
    assert places(comparison, "Shop.Cart.limit/0") == ["lib/cart.ex:#{line + 1}"]
    refute dead_rule(comparison, "Shop.Cart.limit/0")
    refute places(comparison, "Shop.Cart.size/1")
  end

  # `use GenServer` generates a child_spec/1 that names start_link/1.
  test "a generated child specification alone does not make a start function used", ctx do
    %{dead_code: dead_code} = compare(ctx)
    assert "Shop.Idle.start_link/1" in dead_code.not_started
    refute "Shop.Clock.start_link/1" in dead_code.not_started
    refute "Shop.Job.start_link/1" in dead_code.not_started
    refute inspect(dead_code.newly_reported) =~ "start_link"

    started = dead_code.kept_by_inferred["started"]
    assert %{function: "Shop.Clock.start_link/1", from: ["Shop.Supervisor.init/1"]} in started
    assert %{function: "Shop.Job.start_link/1", from: ["Shop.Job.run/1"]} in started
  end

  # Shop.User uses a macro on line 2 only.
  test "a macro explains the calls of the lines it is used on, and no others", ctx do
    added = compare(ctx).functions.added
    assert rule_of(added, "Shop.User", "Shop.Dsl.paths/0") == :macro_expansion

    call = {:remote_function, Shop.Cart, :limit, 0, Shop.User, {:me, 0}, 3}
    {file, record} = Enum.find(ctx.records.files, fn {file, _} -> file =~ "user.ex" end)
    files = Map.put(ctx.records.files, file, %{record | events: [call | record.events]})
    added = compare(%{ctx | records: %{ctx.records | files: files}}).functions.added
    assert rule_of(added, "Shop.User.me/0", "Shop.Cart.limit/0") == :unexplained
  end

  test "callback edges are confirmed by the loaded modules", ctx do
    assert %{checked: checked, failed: failed, not_run: 0} = compare(ctx).callback_check
    assert checked >= 5
    assert failed == %{}

    callbacks = [
      {"Shop.Storage", "Shop.Cart", "fetch", [1]},
      {"Shop.Storage", "Shop.Tax", "fetch", [1]},
      {"Shop.Storage", "Shop.Cart", "total", [1]},
      {"GenServer", "Shop.Idle", "handle_continue", [2]},
      {"Shop.Storage", "Shop.Gone", "fetch", [1]}
    ]

    assert {:ok, failures} = CallbackCheck.failures(callbacks, ctx.records.ebin_dirs)

    assert Enum.map(failures, & &1.reason) == [
             "behaviour not declared",
             "no such callback",
             "not defined",
             "not loaded: UndefinedFunctionError"
           ]
  end

  test "no callbacks to check is no failure" do
    assert CallbackCheck.failures([], []) == {:ok, []}
  end

  test "dev is compared unless declined, and a missing dev is reported", ctx do
    assert {:ok, both} = Comparison.run(ctx.project)
    assert both.environments == ["test", "dev"]
    assert both.environments_missing == %{}

    assert {:ok, test_only} = Comparison.run(ctx.project, dev: false)
    assert test_only.environments == ["test"]
    assert test_only.environments_missing == %{"dev" => "not requested"}
  end

  # The prefix of `alias Shop.{Price, Tax}` is no reference; a type is one.
  test "a module named only in a specification is in both graphs", ctx do
    %{modules: modules} = compare(ctx)
    refute rule_of(modules.missing, "Shop.Cart", "Shop.Item")
    refute is_map_key(modules.missing, :unexplained)
    refute is_map_key(modules.added, :unexplained)
  end

  test "an edge only today's graph has, which no rule covers, is unexplained", ctx do
    graph =
      ctx.graph
      |> Graph.add_edge("Shop.Tax.of/1", "Shop.Cart.limit/0", label: {:calls, :direct})
      |> Graph.add_edge("Shop.Tax", "Shop.User", label: :references)

    comparison = compare(ctx, [names: true], graph)
    assert [%{from: "Shop.Tax.of/1"}] = comparison.functions.missing.unexplained
    assert [%{from: "Shop.Tax", to: "Shop.User"}] = comparison.modules.missing.unexplained
  end

  test "functions the records do not reach are reported with the reason", ctx do
    comparison = compare(ctx)
    named_in = Map.new(comparison.dead_code.named_in, &{&1.function, &1.places})
    assert named_in["Shop.Cart.reload/0"] == ["start.sh:1"]
    assert named_in["Shop.Release.migrate/0"] == ["docker-compose.yml:1"]
    refute named_in["Shop.Release.undo/0"]
    refute dead_rule(comparison, "Shop.Cart.reload/0")
    assert "Shop.Cart.helper/1" in comparison.dead_code.only_uncompiled
    refute is_map_key(comparison.dead_code.newly_reported, :unexplained)
    refute is_map_key(comparison.dead_code.no_longer_reported, :unexplained)
    refute dead_rule(comparison, "Shop.Console.by_name_at_run_time/0")
    refute dead_rule(comparison, "Shop.Price.nightly/1")
    refute dead_rule(comparison, "Shop.Cart.fetch/1")
  end

  # A private project's result can be shared only if nothing in it is a name.
  test "without names the result holds counts only", ctx do
    comparison = compare(ctx, [])
    assert comparison.functions.inferred["callback"] == 1
    assert comparison.dead_code.kept_by_inferred["callback"] == 5
    assert is_integer(comparison.dead_code.only_uncompiled)
    refute inspect(comparison) =~ "Shop"
  end

  test "a project without any function compares as empty", ctx do
    records = %{ctx.records | files: %{}}
    result = Comparison.compare("/nowhere", Graph.new(), %{}, [{"test", records}], [])
    assert %{today: 0, records: 0, missing: missing} = result.functions
    assert missing == %{}
  end

  test "a project that was never compiled is an error" do
    assert {:error, reason} = Comparison.run("/projects/no_such_shop")
    assert reason =~ "no call records"
  end

  test "every rule cites the specification it follows from" do
    assert Enum.all?(Comparison.rules(), fn {rule, text} -> is_atom(rule) and text =~ ":" end)
  end

  # docs/plans/compiled-call-records.md, "The end of step 1".
  test "the comparison is gone by its limit build" do
    assert Mix.Project.config()[:build] < Comparison.limit_build()
  end
end
