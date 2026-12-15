defmodule Giulia.Knowledge.FacadesTest do
  @moduledoc """
  `god_modules` with `include_facades` lists shallow pass-through modules
  (no private functions, high fan-out, near-zero complexity) with what they
  delegate to and how long a facade -> facade chain starts at each.
  """
  use ExUnit.Case, async: false

  alias Giulia.AST.Analysis
  alias Giulia.Context.Store, as: ContextStore
  alias Giulia.Knowledge.{Metrics, Store}

  @config %{min_fan_out: 3, max_complexity: 5, min_delegation_ratio: 0.75}

  setup do
    project = Path.join(System.tmp_dir!(), "giulia_facades_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(project, "lib"))

    on_exit(fn ->
      ContextStore.clear_asts(project)
      File.rm_rf!(project)
    end)

    %{project: project}
  end

  defp index(project, sources) do
    for {name, source} <- sources do
      path = Path.join([project, "lib", name])
      File.write!(path, source)
      {:ok, ast} = Sourceror.parse_string(source)
      ContextStore.put_ast(project, path, Analysis.analyze(ast, source))
    end

    :ok = Store.rebuild(project, ContextStore.all_asts(project))
  end

  defp leaf(name), do: {"#{name}.ex", "defmodule Fc.#{name} do\n  def run(x), do: x\nend\n"}

  @api """
  defmodule Fc.Api do
    defdelegate run_a(x), to: Fc.A, as: :run
    defdelegate run_b(x), to: Fc.B, as: :run
    defdelegate run_c(x), to: Fc.C, as: :run
  end
  """

  @top """
  defmodule Fc.Top do
    defdelegate api(x), to: Fc.Api, as: :run_a
    defdelegate d(x), to: Fc.D, as: :run
    defdelegate e(x), to: Fc.E, as: :run
  end
  """

  @with_private """
  defmodule Fc.WithPrivate do
    def a(x), do: Fc.A.run(helper(x))
    def b(x), do: Fc.B.run(x)
    def c(x), do: Fc.C.run(x)
    defp helper(x), do: x
  end
  """

  @complex """
  defmodule Fc.Complex do
    def a(x) do
      cond do
        x > 1 -> if x > 2, do: Fc.A.run(x), else: Fc.B.run(x)
        x < 0 -> if x < -2, do: Fc.C.run(x), else: :neg
        true -> case x do
          0 -> :zero
          _ -> :other
        end
      end
    end
  end
  """

  # Small, simple and depends on three modules, but builds its own data:
  # not a pass-through.
  @builder """
  defmodule Fc.Builder do
    def new(x), do: %{a: Fc.A.run(x), b: Fc.B.run(x), c: Fc.C.run(x)}
    def label(x), do: "item " <> to_string(x)
  end
  """

  @narrow """
  defmodule Fc.Narrow do
    defdelegate a(x), to: Fc.A, as: :run
    defdelegate b(x), to: Fc.B, as: :run
  end
  """

  defp facades(project) do
    {:ok, result} = Store.find_god_modules(project, include_facades: true)
    Map.new(result.facades, &{&1.module, &1})
  end

  test "a module that only delegates to enough modules is a facade", %{project: project} do
    index(project, [{"api.ex", @api} | Enum.map(~w(A B C), &leaf/1)])

    assert %{
             "Fc.Api" => %{
               public_functions: 3,
               private_functions: 0,
               fan_out: 3,
               complexity: 0,
               delegation_ratio: 1.0,
               delegates_to: ["Fc.A", "Fc.B", "Fc.C"],
               delegation_depth: 1
             }
           } = facades(project)
  end

  # Protects the chain: a facade over a facade counts both.
  test "a facade delegating to a facade has depth 2", %{project: project} do
    index(project, [{"api.ex", @api}, {"top.ex", @top} | Enum.map(~w(A B C D E), &leaf/1)])

    assert %{"Fc.Top" => %{delegation_depth: 2}, "Fc.Api" => %{delegation_depth: 1}} =
             facades(project)
  end

  test "a private function, real logic or few dependencies is not a facade", %{project: project} do
    index(
      project,
      [
        {"wp.ex", @with_private},
        {"cx.ex", @complex},
        {"bd.ex", @builder},
        {"nw.ex", @narrow} | Enum.map(~w(A B C), &leaf/1)
      ]
    )

    assert facades(project) == %{}
  end

  test "without the option the response is unchanged", %{project: project} do
    index(project, [{"api.ex", @api} | Enum.map(~w(A B C), &leaf/1)])

    {:ok, with_false} = Store.find_god_modules(project, include_facades: false)
    {:ok, plain} = Store.find_god_modules(project)
    assert with_false == plain
    refute Map.has_key?(plain, :facades)
  end

  test "the MCP tool passes the option through", %{project: project} do
    index(project, [{"api.ex", @api} | Enum.map(~w(A B C), &leaf/1)])

    {:ok, result} =
      Giulia.MCP.Dispatch.Knowledge.god_modules(%{"path" => project, "include_facades" => "true"})

    assert [%{module: "Fc.Api"}] = result.facades
  end

  test "a delegation cycle between facades ends", %{} do
    graph =
      Graph.new()
      |> Graph.add_vertex("X", [:module])
      |> Graph.add_vertex("Y", [:module])
      |> Graph.add_vertex("Z", [:module])
      |> Graph.add_edges([{"X", "Y"}, {"Y", "X"}, {"X", "Z"}, {"Y", "Z"}])

    functions =
      for m <- ~w(X Y),
          do: %{module: m, name: :f, arity: 1, type: :defdelegate, complexity: 0, file: "f"}

    all_delegate = fn _files ->
      %{"X" => %{public: 1, delegating: 1}, "Y" => %{public: 1, delegating: 1}}
    end

    depths =
      graph
      |> Metrics.facades(functions, %{@config | min_fan_out: 2}, all_delegate)
      |> Map.new(&{&1.module, &1.delegation_depth})

    assert depths == %{"X" => 2, "Y" => 2}
  end

  test "no functions, no facades" do
    assert Metrics.facades(Graph.new(), [], @config, fn _ -> %{} end) == []
  end

  describe "delegations_in_files/1" do
    # Protects the classification a facade's delegation ratio rests on.
    test "counts delegating public functions per module", %{project: project} do
      path = Path.join(project, "lib/d.ex")

      File.write!(path, """
      defmodule D do
        defdelegate a(x), to: Other
        def b(x), do: Other.b(x, [])
        def c(x), do: x |> Other.c()
        def d(x), do: :erlang.phash2(x)
        def e(0), do: Other.zero()
        def e(n), do: Other.e(n)
        def f(x), do: {Other.f(x)}
        def g(x), do: local(x)
        def h(x), do: __MODULE__.g(x)
        def i(x), do: Other.a(x) |> Other.b()
        def j, do: :literal
        defp local(x), do: x

        defmodule Inner do
          defdelegate k(x), to: Other
        end
      end
      """)

      assert %{
               "D" => %{public: 10, delegating: 5},
               "D.Inner" => %{public: 1, delegating: 1}
             } = Metrics.delegations_in_files([path])
    end

    test "unreadable or unparsable files contribute nothing", %{project: project} do
      broken = Path.join(project, "lib/broken.ex")
      File.write!(broken, "defmodule B do\n  def (\n")

      assert Metrics.delegations_in_files([broken, Path.join(project, "missing.ex")]) == %{}
      assert Metrics.delegations_in_files([]) == %{}
    end
  end
end
