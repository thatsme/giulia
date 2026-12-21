defmodule Giulia.Knowledge.DeadCodeCallbacksTest do
  @moduledoc """
  Functions a framework or a dependency calls without a call in the
  project's source are not dead code: callbacks marked `@impl` (of a
  behaviour Giulia does not know), the `render/2` of the error modules a
  Phoenix endpoint names in `render_errors`, and layouts named as
  `{Module, :name}` tuples. An uncalled function next to them still is.
  """
  use ExUnit.Case, async: false

  alias Giulia.AST.Analysis
  alias Giulia.Context.Store, as: ContextStore
  alias Giulia.Knowledge.Store

  @moduletag :tmp_dir

  @files %{
    "lib/app/server.ex" => """
    defmodule App.Server do
      use Some.Library.Server

      @impl true
      def init(info, frame), do: {:ok, {info, frame}}

      @impl Some.Library.Server
      def handle_read(uri, frame), do: {:reply, uri, frame}

      @impl false
      def not_a_callback(x), do: x

      def unused(x), do: x
    end
    """,
    "lib/app_web/error_html.ex" => """
    defmodule AppWeb.ErrorHTML do
      def render(template, _assigns), do: template
    end
    """,
    "lib/app_web/layouts.ex" => """
    defmodule AppWeb.Layouts do
      def root(assigns), do: assigns
      def app(assigns), do: assigns
      def other(assigns), do: assigns
    end
    """,
    "lib/app_web/router.ex" => """
    defmodule AppWeb.Router do
      def pipeline(conn) do
        conn
        |> put_root_layout(html: {AppWeb.Layouts, :root})
        |> put_layout(html: {AppWeb.Layouts, :app})
      end

      defp put_root_layout(conn, _), do: conn
      defp put_layout(conn, _), do: conn
    end
    """,
    "config/config.exs" => """
    import Config

    config :app, AppWeb.Endpoint,
      render_errors: [formats: [html: AppWeb.ErrorHTML], layout: false]
    """
  }

  setup %{tmp_dir: dir} do
    if Process.whereis(ContextStore) == nil, do: start_supervised!({ContextStore, []})
    if Process.whereis(Store) == nil, do: start_supervised!({Store, []})
    ContextStore.clear_asts(dir)
    on_exit(fn -> ContextStore.clear_asts(dir) end)

    for {rel, source} <- @files do
      path = Path.join(dir, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, source)

      if String.starts_with?(rel, "lib/") do
        {:ok, ast} = Sourceror.parse_string(source)
        ContextStore.put_ast(dir, path, Analysis.analyze(ast, source))
      end
    end

    :ok = Store.rebuild(dir, ContextStore.all_asts(dir))
    {:ok, %{dead: dead}} = Store.find_dead_code(dir)
    %{dead: MapSet.new(dead, &"#{&1.module}.#{&1.name}/#{&1.arity}")}
  end

  test "callbacks marked @impl are not dead, whatever the behaviour", %{dead: dead} do
    refute "App.Server.init/2" in dead
    refute "App.Server.handle_read/2" in dead
  end

  test "@impl false and an unmarked uncalled function are dead", %{dead: dead} do
    assert "App.Server.not_a_callback/1" in dead
    assert "App.Server.unused/1" in dead
  end

  test "render/2 of a render_errors module named in config is not dead", %{dead: dead} do
    refute "AppWeb.ErrorHTML.render/2" in dead
  end

  test "layouts named as tuples are not dead; an unnamed layout is", %{dead: dead} do
    refute "AppWeb.Layouts.root/1" in dead
    refute "AppWeb.Layouts.app/1" in dead
    assert "AppWeb.Layouts.other/1" in dead
  end
end
