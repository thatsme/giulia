defmodule Giulia.Knowledge.LoggerHandlerEdgesTest do
  # `:logger.add_handler(id, Mod, config)` makes Erlang's logger call Mod's
  # handler callbacks. Invariant: the function that adds the handler is their
  # caller, labelled {:calls, :logger_handler}, so they are neither dead nor
  # free to remove.
  use ExUnit.Case, async: true

  alias Giulia.AST.Processor
  alias Giulia.Knowledge.{Builder, Metrics}
  alias Giulia.Knowledge.Insights.Impact

  @moduletag :tmp_dir

  @handler """
  defmodule Lh.Handler do
    def log(event, _config), do: event
    def log(event), do: event
    def adding_handler(config), do: {:ok, config}
    def removing_handler(_config), do: :ok
    def changing_config(_action, _old, new), do: {:ok, new}
    def filter_config(config), do: config
    def unused, do: :ok
  end
  """

  @callbacks ~w(adding_handler/1 changing_config/3 filter_config/1 log/2 removing_handler/1)

  defp graph(dir, sources) do
    ast_data =
      for {source, i} <- Enum.with_index(sources), into: %{} do
        path = Path.join(dir, "source_#{i}.ex")
        File.write!(path, source)
        {:ok, data} = Processor.analyze_file(path)
        Giulia.Context.Store.put_ast(dir, path, data)
        {path, data}
      end

    on_exit(fn -> Giulia.Context.Store.clear_asts(dir) end)
    Builder.build_graph(ast_data)
  end

  defp handled(graph, caller) do
    Enum.sort(
      for %{v1: ^caller, v2: to, label: {:calls, :logger_handler}} <- Graph.edges(graph), do: to
    )
  end

  test "the function that adds a handler calls every callback it defines", %{tmp_dir: dir} do
    app = """
    defmodule Lh.App do
      alias Lh.Handler, as: H

      def start do
        :ok = :logger.add_handler(:full, Lh.Handler, %{level: :info})
      end

      def aliased(id, config), do: :logger.add_handler(id, H, config)
    end
    """

    graph = graph(dir, [@handler, app])
    expected = Enum.map(@callbacks, &"Lh.Handler.#{&1}")

    assert handled(graph, "Lh.App.start/0") == expected
    assert handled(graph, "Lh.App.aliased/2") == expected
  end

  test "a module that adds itself, with only some callbacks", %{tmp_dir: dir} do
    own = """
    defmodule Lh.Own do
      def attach, do: :logger.add_handler(__MODULE__, __MODULE__, %{})
      def log(event, _config), do: event
    end
    """

    assert handled(graph(dir, [own]), "Lh.Own.attach/0") == ["Lh.Own.log/2"]
  end

  test "library handlers, variables and other add_handler functions add no edge", ctx do
    app = """
    defmodule Lh.Other do
      def erlang, do: :logger.add_handler(:x, :logger_std_h, %{})
      def variable(module), do: :logger.add_handler(:x, module, %{})
      def nothing, do: :logger.add_handler(:x, nil, %{})
      def project, do: Lh.Registry.add_handler(:x, Lh.Handler, %{})
      def two, do: :logger.add_handler(:x, Lh.Handler)
    end
    """

    graph = graph(ctx.tmp_dir, [@handler, app])

    for name <- ~w(erlang/0 variable/1 nothing/0 project/0 two/0) do
      assert handled(graph, "Lh.Other.#{name}") == []
    end
  end

  test "dead_code and pre_impact_check know the callbacks", %{tmp_dir: dir} do
    app = """
    defmodule Lh.App do
      def start, do: :logger.add_handler(:x, Lh.Handler, %{})
    end
    """

    graph = graph(dir, [@handler, app])

    {:ok, %{dead: dead}} = Metrics.dead_code(graph, dir)

    assert Enum.sort(for d <- dead, d.module == "Lh.Handler", do: {d.name, d.arity}) ==
             [{"log", 1}, {"unused", 0}]

    {:ok, result} =
      Impact.pre_impact_check(graph, dir, %{
        "action" => "remove_function",
        "module" => "Lh.Handler",
        "target" => "log/2"
      })

    assert Enum.map(result.affected_callers, & &1.mfa) == ["Lh.App.start/0"]
  end
end
