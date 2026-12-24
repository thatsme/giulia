defmodule Giulia.Knowledge.TemplateAliasesTest do
  # A `.heex` template sees the aliases of the module it is compiled into:
  # `alias AppWeb.Config.Panel` in config.ex makes `<Panel.show>` in
  # config.html.heex a call to AppWeb.Config.Panel.show/1. Invariant: a
  # function a template names through an alias is not dead code, and an
  # alias of any other module does not count.
  use ExUnit.Case, async: true

  alias Giulia.AST.Processor
  alias Giulia.Context.Store, as: ContextStore
  alias Giulia.Knowledge.{Builder, Metrics}

  @moduletag :tmp_dir

  @panel """
  defmodule AppWeb.Config.Panel do
    def show(assigns), do: assigns
    def title(text), do: text
    def unused(assigns), do: assigns
  end
  """

  defp dead(dir, files) do
    ast_data =
      for {name, source} <- files, reduce: %{} do
        acc ->
          path = Path.join([dir, "lib", name])
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, source)
          if Path.extname(name) == ".ex", do: Map.put(acc, path, analyze(dir, path)), else: acc
      end

    on_exit(fn -> ContextStore.clear_asts(dir) end)
    {:ok, %{dead: dead}} = Metrics.dead_code(Builder.build_graph(ast_data), dir)
    for d <- dead, d.module == "AppWeb.Config.Panel", do: d.name
  end

  defp analyze(dir, path) do
    {:ok, data} = Processor.analyze_file(path)
    ContextStore.put_ast(dir, path, data)
    data
  end

  defp live(directives), do: "defmodule AppWeb.ConfigLive do\n#{directives}\nend\n"

  test "every form of alias in the module next to the template", %{tmp_dir: dir} do
    for {directive, name} <- [
          {"alias AppWeb.Config.Panel", "Panel"},
          {"alias AppWeb.Config.Panel, as: P", "P"},
          {"alias AppWeb.Config.{Other, Panel}", "Panel"},
          {"alias AppWeb.Config", "Config.Panel"}
        ] do
      template = "<div>{#{name}.title(@t)}</div>\n<#{name}.show\n  id=\"x\" />\n"

      assert dead(dir, %{
               "panel.ex" => @panel,
               "config_live.ex" => live(directive),
               "config_live.html.heex" => template
             }) == ["unused"]
    end
  end

  test "an alias a used project module injects, for an embedded template", %{tmp_dir: dir} do
    web = """
    defmodule AppWeb do
      def html do
        quote do
          alias AppWeb.Config.Panel
        end
      end

      defmacro __using__(which), do: apply(__MODULE__, which, [])
    end
    """

    page = """
    defmodule AppWeb.PageHTML do
      use AppWeb, :html
      embed_templates "page_html/*"
    end
    """

    assert dead(dir, %{
             "panel.ex" => @panel,
             "app_web.ex" => web,
             "page_html.ex" => page,
             "page_html/home.html.heex" => "<Panel.show>{Panel.title(@t)}</Panel.show>"
           }) == ["unused"]
  end

  test "the module's own alias wins over an injected one of the same name", %{tmp_dir: dir} do
    web = "defmodule AppWeb do\n  alias Lib.Panel\nend\n"

    assert dead(dir, %{
             "panel.ex" => @panel,
             "app_web.ex" => web,
             "config_live.ex" => live("use AppWeb\nalias AppWeb.Config.Panel"),
             "config_live.html.heex" => "<Panel.show />{Panel.title(@t)}"
           }) == ["unused"]
  end

  test "aliases of another module, or to another module, do not count", %{tmp_dir: dir} do
    template = "<Panel.show />{Panel.title(@t)}"
    all = ["show", "title", "unused"]

    assert dead(dir, %{
             "panel.ex" => @panel,
             "other.ex" => "defmodule AppWeb.Other do\n  alias AppWeb.Config.Panel\nend\n",
             "config_live.ex" => live(""),
             "config_live.html.heex" => template,
             "unbound.html.heex" => template
           }) == all

    assert dead(dir, %{"config_live.ex" => live("alias Lib.Panel")}) == all
  end
end
