defmodule Giulia.Knowledge.RenderEdgesTest do
  # `render(conn, :show)` in a controller calls show/1 of its view module,
  # which Phoenix names after the controller (UserController -> UserHTML,
  # UserJSON). Invariant: the function with the render is the caller, labelled
  # {:calls, :view_render}, so the template is neither dead nor free to remove.
  use ExUnit.Case, async: true

  alias Giulia.AST.Processor
  alias Giulia.Knowledge.{Builder, Metrics}
  alias Giulia.Knowledge.Insights.Impact

  @moduletag :tmp_dir

  @html """
  defmodule Rd.UserHTML do
    def index(assigns), do: assigns
    def show(assigns), do: assigns
    def edit(assigns), do: assigns
    def show(assigns, _other), do: assigns
  end
  """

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

  defp renders(graph) do
    Enum.sort(
      for %{v1: a, v2: b, label: {:calls, :view_render}} <- Graph.edges(graph), do: {a, b}
    )
  end

  test "plain, piped and private-function renders, with and without assigns", %{tmp_dir: dir} do
    controller = """
    defmodule Rd.UserController do
      use Rd.Web, :controller

      def index(conn, _params), do: render(conn, :index)

      def show(conn, %{"id" => id}) do
        case id do
          "" -> conn |> put_status(404) |> render(:index, users: [])
          _ -> render(conn, :show, id: id)
        end
      end

      def update(conn, _params), do: form(conn)
      defp form(conn), do: conn |> render(:edit)
    end
    """

    assert renders(graph(dir, [@html, controller])) == [
             {"Rd.UserController.form/1", "Rd.UserHTML.edit/1"},
             {"Rd.UserController.index/2", "Rd.UserHTML.index/1"},
             {"Rd.UserController.show/2", "Rd.UserHTML.index/1"},
             {"Rd.UserController.show/2", "Rd.UserHTML.show/1"}
           ]
  end

  test "the HTML and the JSON module of a controller both render", %{tmp_dir: dir} do
    json = """
    defmodule Rd.UserJSON do
      def show(assigns), do: assigns
    end
    """

    controller = """
    defmodule Rd.UserController do
      def show(conn, _params), do: render(conn, :show)
    end
    """

    assert renders(graph(dir, [@html, json, controller])) == [
             {"Rd.UserController.show/2", "Rd.UserHTML.show/1"},
             {"Rd.UserController.show/2", "Rd.UserJSON.show/1"}
           ]
  end

  test "each controller of a file renders its own views", %{tmp_dir: dir} do
    source = """
    defmodule Rd.OneController do
      def show(conn, _params), do: render(conn, :show)
    end

    defmodule Rd.OneHTML do
      def show(assigns), do: assigns
    end

    defmodule Rd.TwoController do
      def list(conn, _params), do: render(conn, :show)
    end

    defmodule Rd.TwoHTML do
      def show(assigns), do: assigns
    end
    """

    assert renders(graph(dir, [source])) == [
             {"Rd.OneController.show/2", "Rd.OneHTML.show/1"},
             {"Rd.TwoController.list/2", "Rd.TwoHTML.show/1"}
           ]
  end

  test "a missing template, a variable, nil and a string add no edge", %{tmp_dir: dir} do
    controller = """
    defmodule Rd.UserController do
      def a(conn, _params), do: render(conn, :missing)
      def b(conn, %{t: template}), do: render(conn, template)
      def c(conn, _params), do: render(conn, nil)
      def d(conn, _params), do: render(conn, "show")
      def e(conn, _params), do: render(conn, [])
      def f(_conn, _params), do: render(:show)
    end
    """

    assert renders(graph(dir, [@html, controller])) == []
  end

  test "a module that is no controller, or defines render itself, adds no edge", ctx do
    helper = """
    defmodule Rd.User do
      def show(conn), do: render(conn, :show)
    end
    """

    own = """
    defmodule Rd.UserController do
      def show(conn, _params), do: render(conn, :show)
      defp render(conn, name), do: {conn, name}
    end
    """

    assert renders(graph(ctx.tmp_dir, [@html, helper, own])) == []
  end

  test "dead_code and pre_impact_check know the rendered template", %{tmp_dir: dir} do
    controller = """
    defmodule Rd.UserController do
      def show(conn, _params), do: render(conn, :show)
    end
    """

    html = """
    defmodule Rd.UserHTML do
      def show(assigns), do: assigns
      def unused(assigns), do: assigns
    end
    """

    graph = graph(dir, [html, controller])
    {:ok, %{dead: dead}} = Metrics.dead_code(graph, dir)
    names = Enum.map(dead, &"#{&1.module}.#{&1.name}")
    assert "Rd.UserHTML.unused" in names
    refute "Rd.UserHTML.show" in names

    {:ok, result} =
      Impact.pre_impact_check(graph, dir, %{
        "action" => "remove_function",
        "module" => "Rd.UserHTML",
        "target" => "show/1"
      })

    assert Enum.map(result.affected_callers, & &1.module) == ["Rd.UserController"]
  end
end
