defmodule Giulia.Knowledge.RouteBodyEdgesTest do
  # Plug.Router compiles `get "/x" do ... end` into a generated function, so
  # the body belongs to no function of the source. Invariant: what a route body
  # calls has the router module as its caller, labelled {:calls, :route_body}.
  # The same holds for `plug :name`, which calls name/2: {:calls, :function_plug},
  # and for `plug Mod`, which calls Mod.init/1 and Mod.call/2: {:calls, :module_plug}.
  use ExUnit.Case, async: true

  alias Giulia.AST.Processor
  alias Giulia.Knowledge.Builder
  alias Giulia.Knowledge.Insights.Impact

  @moduletag :tmp_dir

  @store """
  defmodule Rt.Store do
    def all, do: []
    def get(id), do: id
    def get(id, opts), do: {id, opts}
    def format(x), do: x
    def unused, do: :ok
  end
  """

  @helpers """
  defmodule Rt.Helpers do
    def send_json(conn, body), do: {conn, body}
  end
  """

  defp graph(dir, sources) do
    ast_data =
      for {source, i} <- Enum.with_index(sources), into: %{} do
        path = Path.join(dir, "source_#{i}.ex")
        File.write!(path, source)
        {:ok, data} = Processor.analyze_file(path)
        {path, data}
      end

    Builder.build_graph(ast_data)
  end

  defp route_targets(graph, router), do: targets(graph, router, :route_body)
  defp plug_targets(graph, module), do: Enum.sort(targets(graph, module, :function_plug))

  defp targets(graph, module, via) do
    for %{v1: ^module, v2: to, label: {:calls, ^via}} <- Graph.edges(graph), do: to
  end

  test "calls, pipes, captures and local calls in a route body", %{tmp_dir: dir} do
    router = """
    defmodule Rt.Router do
      use Plug.Router
      alias Rt.Store, as: S

      plug :match
      plug :dispatch

      get "/all" do
        Enum.map(S.all(), &Rt.Store.format/1)
      end

      post "/one", do: conn |> id() |> Rt.Store.get(limit: 1)

      match _ do
        fallback(conn)
      end

      defp id(conn), do: conn
      defp fallback(conn), do: conn
    end
    """

    assert Enum.sort(route_targets(graph(dir, [@store, router]), "Rt.Router")) == [
             "Rt.Router.fallback/1",
             "Rt.Router.id/1",
             "Rt.Store.all/0",
             "Rt.Store.format/1",
             "Rt.Store.get/2"
           ]
  end

  test "a router that gets Plug.Router and its imports from a project module", %{tmp_dir: dir} do
    base = """
    defmodule Rt.Base do
      defmacro __using__(_opts) do
        quote do
          use Plug.Router
          import Rt.Helpers
        end
      end
    end
    """

    router = """
    defmodule Rt.Injected do
      use Rt.Base

      get "/one" do
        send_json(conn, Rt.Store.get(1))
      end
    end
    """

    assert Enum.sort(route_targets(graph(dir, [@store, @helpers, base, router]), "Rt.Injected")) ==
             ["Rt.Helpers.send_json/2", "Rt.Store.get/1"]
  end

  test "a router module used through an alias", %{tmp_dir: dir} do
    base = """
    defmodule Rt.Aliased do
      defmacro __using__(_opts) do
        quote do
          use Plug.Router
        end
      end
    end
    """

    routers = """
    defmodule Rt.Short do
      alias Rt.Aliased
      use Aliased
      get "/", do: Rt.Store.all()
    end
    """

    renamed = """
    defmodule Rt.Renamed do
      alias Rt.Aliased, as: Web
      use Web
      get "/", do: Rt.Store.get(1)
    end
    """

    graph = graph(dir, [@store, base, routers, renamed])
    assert route_targets(graph, "Rt.Short") == ["Rt.Store.all/0"]
    assert route_targets(graph, "Rt.Renamed") == ["Rt.Store.get/1"]
  end

  test "an alias inside a route body applies to that route", %{tmp_dir: dir} do
    router = """
    defmodule Rt.Scoped do
      use Plug.Router

      get "/all" do
        alias Rt.Store
        Store.all()
      end
    end
    """

    assert route_targets(graph(dir, [@store, router]), "Rt.Scoped") == ["Rt.Store.all/0"]
  end

  test "each router in a file is credited with its own routes", %{tmp_dir: dir} do
    routers = """
    defmodule Rt.One do
      use Plug.Router
      get "/", do: Rt.Store.all()
    end

    defmodule Rt.Two do
      use Plug.Router
      get "/", do: Rt.Store.get(1)
    end
    """

    graph = graph(dir, [@store, routers])
    assert route_targets(graph, "Rt.One") == ["Rt.Store.all/0"]
    assert route_targets(graph, "Rt.Two") == ["Rt.Store.get/1"]
  end

  test "get/2 with a block in a module that is no router adds no edge", %{tmp_dir: dir} do
    other = """
    defmodule Rt.Dsl do
      use Rt.SomethingElse

      get "/all" do
        Rt.Store.all()
      end
    end
    """

    assert route_targets(graph(dir, [@store, other]), "Rt.Dsl") == []
  end

  describe "routes with to:" do
    @target """
    defmodule To.Plug do
      def init(opts), do: opts
      def call(conn, _opts), do: conn
    end
    """

    @both ["To.Plug.call/2", "To.Plug.init/1"]

    defp module_plugs(graph, module), do: Enum.sort(targets(graph, module, :module_plug))

    test "a verb, match and forward call the plug", %{tmp_dir: dir} do
      routes = [
        ~s|get "/a", to: To.Plug|,
        ~s|match "/b", via: :get, to: Short, init_opts: [x: 1]|,
        ~s|forward "/c", to: Short|,
        ~s|forward("/d", to: To.Plug, init_opts: [x: 1])|
      ]

      for {route, i} <- Enum.with_index(routes) do
        router = """
        defmodule To.Router#{i} do
          use Plug.Router
          alias To.Plug, as: Short
          #{route}
        end
        """

        assert {route, module_plugs(graph(dir, [@target, router]), "To.Router#{i}")} ==
                 {route, @both}
      end
    end

    test "forward to a function plug calls name/2", %{tmp_dir: dir} do
      router = """
      defmodule To.Local do
        use Plug.Router
        forward "/x", to: :local
        def local(conn, _opts), do: conn
      end
      """

      assert plug_targets(graph(dir, [router]), "To.Local") == ["To.Local.local/2"]
    end

    test "a module that is no Plug router adds no edge", %{tmp_dir: dir} do
      other = """
      defmodule To.Other do
        use To.Dsl
        get "/a", to: To.Plug
        def run(conn), do: send_to(conn, to: To.Plug)
        defp send_to(conn, _opts), do: conn
      end
      """

      assert module_plugs(graph(dir, [@target, other]), "To.Other") == []
    end

    test "a Phoenix forward calls the plug, resolved in its scope", %{tmp_dir: dir} do
      router = """
      defmodule To.Phoenix do
        use Phoenix.Router
        forward "/a", To.Plug

        scope "/", To do
          forward "/b", Scoped, level: 1
        end
      end
      """

      scoped = """
      defmodule To.Scoped do
        def init(opts), do: opts
        def call(conn, _opts), do: conn
      end
      """

      graph = graph(dir, [@target, scoped, router])

      assert Enum.sort(targets(graph, "To.Phoenix", :router_dispatch)) ==
               @both ++ ["To.Scoped.call/2", "To.Scoped.init/1"]
    end
  end

  test "routes without a body and calls to unknown functions add no edge", %{tmp_dir: dir} do
    router = """
    defmodule Rt.Bodyless do
      use Plug.Router
      get "/a", to: Rt.Store
      forward "/b", to: Rt.Store

      get "/c" do
      end

      get "/d", do: Rt.Store.missing(conn)
    end
    """

    assert route_targets(graph(dir, [@store, router]), "Rt.Bodyless") == []
  end

  describe "plug :name" do
    @plugs """
    defmodule Pl.Auth do
      def require_user(conn, _opts), do: conn
      def other(conn, _opts), do: conn
    end
    """

    test "calls name/2 of the module, with options or a guard too", %{tmp_dir: dir} do
      controller = """
      defmodule Pl.Controller do
        use Pl.Web, :controller

        plug :load
        plug :scope, level: 1
        plug :guarded when action in [:show]
        plug :both, [level: 1] when action in [:show]

        def show(conn, _params), do: conn
        def load(conn, _opts), do: conn
        def load(conn), do: conn
        defp scope(conn, _opts), do: conn
        defp guarded(conn, _opts), do: conn
        defp both(conn, _opts), do: conn
      end
      """

      assert plug_targets(graph(dir, [controller]), "Pl.Controller") == [
               "Pl.Controller.both/2",
               "Pl.Controller.guarded/2",
               "Pl.Controller.load/2",
               "Pl.Controller.scope/2"
             ]
    end

    test "resolves through an import, inside a pipeline block", %{tmp_dir: dir} do
      router = """
      defmodule Pl.Router do
        use Phoenix.Router
        import Pl.Auth, only: [require_user: 2]

        pipeline :browser do
          plug :fetch_session
          plug :require_user
          plug :other
        end
      end
      """

      assert plug_targets(graph(dir, [@plugs, router]), "Pl.Router") == [
               "Pl.Auth.require_user/2"
             ]
    end

    test "resolves through an import that a project __using__ injects", %{tmp_dir: dir} do
      web = """
      defmodule Pl.Base do
        defmacro __using__(_opts) do
          quote do
            use Plug.Builder
            import Pl.Auth
          end
        end
      end
      """

      pipeline = """
      defmodule Pl.Injected do
        use Pl.Base
        plug :require_user
      end
      """

      assert plug_targets(graph(dir, [@plugs, web, pipeline]), "Pl.Injected") == [
               "Pl.Auth.require_user/2"
             ]
    end

    test "unknown functions, plugs in a quote or a function body add no edge", %{tmp_dir: dir} do
      other = """
      defmodule Pl.Other do
        use Plug.Builder
        plug :missing

        defmacro __using__(_opts) do
          quote do
            plug :quoted
          end
        end

        def run, do: plug(:in_body)
        def quoted(conn, _opts), do: conn
        def in_body(conn, _opts), do: conn
        defp plug(name), do: name
      end
      """

      assert plug_targets(graph(dir, [@plugs, other]), "Pl.Other") == []
    end
  end

  describe "plug Mod" do
    @module_plug """
    defmodule Pl.RequireAuth do
      def init(opts), do: opts
      def call(conn, _opts), do: conn
      def call(conn), do: conn
    end
    """

    test "calls init/1 and call/2, in a pipeline block too", %{tmp_dir: dir} do
      router = """
      defmodule Pl.ModRouter do
        use Phoenix.Router

        pipeline :auth do
          plug(Pl.RequireAuth)
        end
      end
      """

      assert targets(graph(dir, [@module_plug, router]), "Pl.ModRouter", :module_plug)
             |> Enum.sort() == ["Pl.RequireAuth.call/2", "Pl.RequireAuth.init/1"]
    end

    test "resolves an alias, with options and a guard", %{tmp_dir: dir} do
      controller = """
      defmodule Pl.ModController do
        use Pl.Web, :controller
        alias Pl.RequireAuth, as: Auth
        plug Auth, [level: 1] when action in [:show]
      end
      """

      assert targets(graph(dir, [@module_plug, controller]), "Pl.ModController", :module_plug)
             |> Enum.sort() == ["Pl.RequireAuth.call/2", "Pl.RequireAuth.init/1"]
    end

    test "library modules, and plugs in a quote or a body, add no edge", %{tmp_dir: dir} do
      other = """
      defmodule Pl.ModOther do
        use Plug.Builder
        plug Plug.Logger

        defmacro __using__(_opts) do
          quote do
            plug Pl.RequireAuth
          end
        end

        def run, do: plug(Pl.RequireAuth)
        defp plug(module), do: module
      end
      """

      assert targets(graph(dir, [@module_plug, other]), "Pl.ModOther", :module_plug) == []
    end

    test "pre_impact_check reports the module with the plug", %{tmp_dir: dir} do
      pipeline = """
      defmodule Pl.ModImpact do
        use Plug.Builder
        plug Pl.RequireAuth
      end
      """

      {:ok, result} =
        Impact.pre_impact_check(graph(dir, [@module_plug, pipeline]), dir, %{
          "action" => "remove_function",
          "module" => "Pl.RequireAuth",
          "target" => "call/2"
        })

      assert Enum.map(result.affected_callers, & &1.module) == ["Pl.ModImpact"]
    end
  end

  test "pre_impact_check reports the router", %{tmp_dir: dir} do
    router = """
    defmodule Rt.Impact do
      use Plug.Router
      get "/", do: Rt.Store.all()
    end
    """

    {:ok, result} =
      Impact.pre_impact_check(graph(dir, [@store, router]), dir, %{
        "action" => "remove_function",
        "module" => "Rt.Store",
        "target" => "all/0"
      })

    assert Enum.map(result.affected_callers, & &1.module) == ["Rt.Impact"]
  end
end
