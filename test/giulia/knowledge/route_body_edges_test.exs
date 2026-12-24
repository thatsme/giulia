defmodule Giulia.Knowledge.RouteBodyEdgesTest do
  # Plug.Router compiles `get "/x" do ... end` into a generated function, so
  # the body belongs to no function of the source. Invariant: what a route body
  # calls has the router module as its caller, labelled {:calls, :route_body}.
  # The same holds for `plug :name`, which calls name/2: {:calls, :function_plug},
  # and for `plug Mod`, which calls Mod.init/1 and Mod.call/2: {:calls, :module_plug}.
  # A plug in `pipe_through` is the same; a mount hook is {:calls, :on_mount}.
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

  describe "pipe_through" do
    test "names a function plug alone or in a list, imported or local", %{tmp_dir: dir} do
      router = """
      defmodule Pl.Through do
        use Phoenix.Router
        import Pl.Auth

        scope "/a" do
          pipe_through [:browser, :require_user]
        end

        scope "/b" do
          pipe_through :other
        end

        pipe_through([:local])
        def local(conn, _opts), do: conn
      end
      """

      assert plug_targets(graph(dir, [@plugs, router]), "Pl.Through") == [
               "Pl.Auth.other/2",
               "Pl.Auth.require_user/2",
               "Pl.Through.local/2"
             ]
    end

    test "names a module plug", %{tmp_dir: dir} do
      plug = """
      defmodule Pl.ThroughPlug do
        def init(opts), do: opts
        def call(conn, _opts), do: conn
      end
      """

      router = """
      defmodule Pl.ThroughMod do
        use Phoenix.Router
        pipe_through [:browser, Pl.ThroughPlug]
      end
      """

      assert module_plugs(graph(dir, [plug, router]), "Pl.ThroughMod") ==
               ["Pl.ThroughPlug.call/2", "Pl.ThroughPlug.init/1"]
    end

    test "an empty list, a variable, a pipeline and a function body add no edge", ctx do
      router = """
      defmodule Pl.ThroughNone do
        use Phoenix.Router
        import Pl.Auth
        @plugs [:other]
        pipe_through []
        pipe_through nil
        pipe_through @plugs
        pipe_through :browser
        def run, do: pipe_through(:require_user)
        defp pipe_through(name), do: name
      end
      """

      assert plug_targets(graph(ctx.tmp_dir, [@plugs, router]), "Pl.ThroughNone") == []
    end
  end

  describe "on_mount" do
    @hooks """
    defmodule Mt.Auth do
      def on_mount(:user, _params, _session, socket), do: {:cont, socket}
    end
    """

    defp mounts(graph, module), do: Enum.sort(targets(graph, module, :on_mount))

    test "every form of a live_session option calls on_mount/4", %{tmp_dir: dir} do
      forms = ["Mt.Auth", "{Mt.Auth, :user}", "[Mt.Auth]", "[{Lib.Hook, :x}, {Short, :user}]"]

      for {form, i} <- Enum.with_index(forms) do
        router = """
        defmodule Mt.Router#{i} do
          use Phoenix.Router
          alias Mt.Auth, as: Short

          scope "/", Mt do
            live_session :signed_in, on_mount: #{form}, layout: false do
              live "/", Page
            end
          end
        end
        """

        assert {form, mounts(graph(dir, [@hooks, router]), "Mt.Router#{i}")} ==
                 {form, ["Mt.Auth.on_mount/4"]}
      end
    end

    test "a LiveView names a hook, its own too", %{tmp_dir: dir} do
      live = """
      defmodule Mt.Live do
        use Phoenix.LiveView
        on_mount {Mt.Auth, :user}
        on_mount {__MODULE__, :own}
        def on_mount(:own, _params, _session, socket), do: {:cont, socket}
      end
      """

      assert mounts(graph(dir, [@hooks, live]), "Mt.Live") ==
               ["Mt.Auth.on_mount/4", "Mt.Live.on_mount/4"]
    end

    test "a session without hooks, a missing hook and a variable add no edge", ctx do
      router = """
      defmodule Mt.None do
        use Phoenix.Router
        @hook Mt.Auth
        live_session :a do
        end
        live_session :b, on_mount: [] do
        end
        live_session :c, on_mount: [Mt.Missing, @hook] do
        end
        on_mount nil
      end
      """

      assert mounts(graph(ctx.tmp_dir, [@hooks, router]), "Mt.None") == []
    end
  end

  # Invariant: a function only the router names is in use, for both answers
  # someone reads before deleting it.
  test "dead_code and pre_impact_check know what the router names", %{tmp_dir: dir} do
    auth = """
    defmodule Dc.Auth do
      def require_user(conn, _opts), do: conn
      def on_mount(_name, _params, _session, socket), do: {:cont, socket}
      def unused(conn, _opts), do: conn
    end
    """

    router = """
    defmodule Dc.Router do
      use Phoenix.Router
      import Dc.Auth
      pipe_through [:browser, :require_user]
      live_session :a, on_mount: [{Dc.Auth, :user}] do
      end
    end
    """

    graph = graph(dir, [auth, router])

    for path <- Path.wildcard(Path.join(dir, "*.ex")) do
      {:ok, data} = Processor.analyze_file(path)
      Giulia.Context.Store.put_ast(dir, path, data)
    end

    on_exit(fn -> Giulia.Context.Store.clear_asts(dir) end)

    {:ok, %{dead: dead}} = Giulia.Knowledge.Metrics.dead_code(graph, dir)
    assert Enum.map(dead, & &1.name) == ["unused"]

    {:ok, result} =
      Impact.pre_impact_check(graph, dir, %{
        "action" => "remove_function",
        "module" => "Dc.Auth",
        "target" => "require_user/2"
      })

    assert Enum.map(result.affected_callers, & &1.module) == ["Dc.Router"]
  end

  describe "body_reader" do
    @readers """
    defmodule Br.Reader do
      def read(conn, opts), do: {conn, opts}
      def read(conn, opts, limit), do: {conn, opts, limit}
      def read, do: nil
    end
    """

    defp reader_targets(dir, options) do
      endpoint = """
      defmodule Br.Endpoint do
        use Phoenix.Endpoint, otp_app: :br
        alias Br.Reader, as: R
        plug Plug.Parsers, #{options}
      end
      """

      targets(graph(dir, [@readers, endpoint]), "Br.Endpoint", :body_reader)
    end

    test "is called with the conn and the options before its own arguments", ctx do
      for {options, target} <- [
            {"parsers: [:json], body_reader: {Br.Reader, :read, []}", "read/2"},
            {"[body_reader: {R, :read, [100]}, pass: []]", "read/3"}
          ] do
        assert reader_targets(ctx.tmp_dir, options) == ["Br.Reader.#{target}"]
      end
    end

    test "nil, an unknown function, a variable or other arguments add no edge", ctx do
      for options <- [
            "parsers: [:json]",
            "body_reader: nil",
            "body_reader: {Br.Reader, :missing, []}",
            "body_reader: {Br.Reader, :read, @args}",
            "body_reader: {Br.Reader, :read}",
            "body_reader: reader",
            "[]"
          ] do
        assert reader_targets(ctx.tmp_dir, options) == []
      end
    end

    test "dead_code and pre_impact_check know the reader", %{tmp_dir: dir} do
      endpoint = """
      defmodule Br.Endpoint do
        use Phoenix.Endpoint, otp_app: :br
        plug Plug.Parsers, body_reader: {Br.Reader, :read, []}
      end
      """

      graph = graph(dir, [@readers, endpoint])

      for path <- Path.wildcard(Path.join(dir, "*.ex")) do
        {:ok, data} = Processor.analyze_file(path)
        Giulia.Context.Store.put_ast(dir, path, data)
      end

      on_exit(fn -> Giulia.Context.Store.clear_asts(dir) end)

      {:ok, %{dead: dead}} = Giulia.Knowledge.Metrics.dead_code(graph, dir)
      assert Enum.sort(Enum.map(dead, & &1.arity)) == [0, 3]

      {:ok, result} =
        Impact.pre_impact_check(graph, dir, %{
          "action" => "remove_function",
          "module" => "Br.Reader",
          "target" => "read/2"
        })

      assert Enum.map(result.affected_callers, & &1.module) == ["Br.Endpoint"]
    end
  end

  describe "live_dashboard" do
    @telemetry """
    defmodule Ld.Telemetry do
      def metrics, do: []
      def metrics(extra), do: extra
      def custom, do: []
    end
    """

    defp dashboard_router(options) do
      """
      defmodule Ld.Router do
        use Phoenix.Router
        import Phoenix.LiveDashboard.Router
        alias Ld.Telemetry, as: T

        if Application.compile_env(:ld, :dev_routes) do
          scope "/dev" do
            live_dashboard "/dashboard"#{options}
          end
        end
      end
      """
    end

    defp dashboard_targets(dir, router),
      do: targets(graph(dir, [@telemetry, router]), "Ld.Router", :live_dashboard)

    test "metrics: Mod calls metrics/0, {Mod, :name} calls name/0", %{tmp_dir: dir} do
      for {options, target} <- [
            {", metrics: Ld.Telemetry", "metrics/0"},
            {", ecto_repos: [], metrics: T", "metrics/0"},
            {", metrics: {Ld.Telemetry, :custom}", "custom/0"}
          ] do
        assert dashboard_targets(dir, dashboard_router(options)) == ["Ld.Telemetry.#{target}"]
      end
    end

    test "no option, nil, false, an unknown name and a function body add no edge", ctx do
      in_body = """
      defmodule Ld.Router do
        use Phoenix.Router
        def run, do: live_dashboard("/x", metrics: Ld.Telemetry)
        defp live_dashboard(path, options), do: {path, options}
      end
      """

      options = [
        "",
        ", []",
        ", metrics: nil",
        ", metrics: false",
        ", metrics: {Ld.Telemetry, :missing}",
        ", metrics: Ld.Missing",
        ", metrics: telemetry"
      ]

      for router <- [in_body | Enum.map(options, &dashboard_router/1)] do
        assert dashboard_targets(ctx.tmp_dir, router) == []
      end
    end

    test "dead_code and pre_impact_check know the metrics function", %{tmp_dir: dir} do
      graph = graph(dir, [@telemetry, dashboard_router(", metrics: Ld.Telemetry")])

      for path <- Path.wildcard(Path.join(dir, "*.ex")) do
        {:ok, data} = Processor.analyze_file(path)
        Giulia.Context.Store.put_ast(dir, path, data)
      end

      on_exit(fn -> Giulia.Context.Store.clear_asts(dir) end)

      {:ok, %{dead: dead}} = Giulia.Knowledge.Metrics.dead_code(graph, dir)
      assert Enum.sort(Enum.map(dead, &{&1.name, &1.arity})) == [{"custom", 0}, {"metrics", 1}]

      {:ok, result} =
        Impact.pre_impact_check(graph, dir, %{
          "action" => "remove_function",
          "module" => "Ld.Telemetry",
          "target" => "metrics/0"
        })

      assert Enum.map(result.affected_callers, & &1.module) == ["Ld.Router"]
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
