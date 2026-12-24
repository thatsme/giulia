defmodule Giulia.Compiled.ComparisonTest do
  @moduledoc """
  Compiles one invented shop and compares its two graphs.

  Protects: a difference is counted under a rule only where the rule's
  specification applies, and as unexplained otherwise.
  """

  use ExUnit.Case, async: true

  alias Giulia.Compiled.{Comparison, Records}
  alias Giulia.Context.Store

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
    end
    """,
    "lib/user.ex" => "defmodule Shop.User do\n  use Shop.Dsl\n  def me, do: all()\nend\n",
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
    build = Path.join(root, "build")

    for {file, content} <- @files do
      path = Path.join(project, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
    end

    on_exit(fn ->
      File.rm_rf!(root)
      Store.clear_asts(project)
    end)

    env = [{"MIX_ENV", "test"}, {"MIX_BUILD_PATH", build}, {"MIX_DEPS_PATH", root <> "/deps"}]
    {_output, 0} = Records.mix_compile(project, build, env)
    {:ok, records} = Records.load(build)

    asts =
      for file <- Path.wildcard(project <> "/{lib,test}/**/*.{ex,exs}"), into: %{} do
        {:ok, data} = Giulia.AST.Processor.analyze_file(file)
        Store.put_ast(project, file, data)
        {file, data}
      end

    graph = Giulia.Knowledge.Builder.build_graph(asts)
    %{project: project, asts: asts, graph: graph, records: records}
  end

  defp compare(ctx, opts \\ [names: true], graph \\ nil) do
    environments = [{"test", ctx.records}]
    Comparison.compare(ctx.project, graph || ctx.graph, ctx.asts, environments, opts)
  end

  defp rule_of(groups, from, to) do
    Enum.find_value(groups, fn {rule, edges} ->
      Enum.any?(edges, &(&1.from == from and &1.to == to)) && rule
    end)
  end

  defp dead_rule(comparison, function) do
    Enum.find_value(comparison.dead_code.newly_reported, fn {rule, functions} ->
      function in functions && rule
    end)
  end

  test "edges between functions are assigned to the rule that gives them", ctx do
    %{functions: functions} = compare(ctx)
    assert rule_of(functions.added, "Shop.Storage", "Shop.Cart.fetch/1") == :callback
    assert rule_of(functions.missing, "Shop.Dsl.shared/0", "Shop.Dsl.paths/0") == :quoted_code
    refute is_map_key(functions.missing, :unexplained)
    refute is_map_key(functions.added, :unexplained)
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
    assert dead_rule(comparison, "Shop.Cart.reload/0") == :named_in_script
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
    assert comparison.functions.added.callback == 1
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
