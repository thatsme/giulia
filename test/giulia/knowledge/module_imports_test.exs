defmodule Giulia.Knowledge.ModuleImportsTest do
  @moduledoc """
  The modules each module imports, explicitly or through a `use` of a
  project module, and the calls a local call may reach through them
  (dead-code detection).
  """
  use ExUnit.Case, async: true

  alias Giulia.Knowledge.ModuleImports

  setup do
    dir = Path.join(System.tmp_dir!(), "giulia_imports_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  defp write!(dir, name, source) do
    path = Path.join(dir, name)
    File.write!(path, source)
    path
  end

  defp module(name), do: %{name: name, line: 1}

  describe "by_module/1" do
    test "explicit imports, with a literal only: list", %{dir: dir} do
      path = write!(dir, "page.ex", "defmodule Page do\nend\n")

      asts = %{
        path => %{
          modules: [module("Page")],
          imports: [
            %{type: :import, module: "App.Helpers", line: 2},
            %{type: :import, module: "App.Format", only: ["short/2"], line: 3},
            %{type: :import, module: "App.Other", only: "unresolved", line: 4},
            %{type: :alias, module: "App.Store", line: 5}
          ]
        }
      }

      assert %{"Page" => imports} = ModuleImports.by_module(asts)

      assert imports == [
               %{module: "App.Helpers", only: nil},
               %{module: "App.Format", only: ["short/2"]},
               %{module: "App.Other", only: nil}
             ]
    end

    # Protects: an import a project module injects with `use` (a shared
    # router base, Phoenix's `use MyAppWeb, :html`) reaches the imported
    # module's functions from the using module.
    test "imports written in the quote of a used project module", %{dir: dir} do
      web =
        write!(dir, "web.ex", """
        defmodule AppWeb do
          def html do
            quote do
              import AppWeb.CoreComponents
              import __MODULE__.Gettext
              alias AppWeb.Router
            end
          end

          defmacro __using__(which), do: apply(__MODULE__, which, [])
        end
        """)

      page = write!(dir, "page.ex", "defmodule AppWeb.Page do\nend\n")

      asts = %{
        web => %{modules: [module("AppWeb")], imports: []},
        page => %{
          modules: [module("AppWeb.Page")],
          imports: [%{type: :use, module: "AppWeb", line: 2}]
        }
      }

      assert %{"AppWeb.Page" => imports} = ModuleImports.by_module(asts)
      modules = Enum.map(imports, & &1.module)
      assert "AppWeb.CoreComponents" in modules
      assert "AppWeb.Gettext" in modules
      refute "AppWeb.Router" in modules
    end

    test "a use of a dependency or a file that no longer parses adds nothing", %{dir: dir} do
      broken = write!(dir, "broken.ex", "defmodule Broken do\n  quote do\n")
      page = write!(dir, "page.ex", "defmodule Page do\nend\n")

      asts = %{
        broken => %{modules: [module("Broken")], imports: []},
        page => %{
          modules: [module("Page")],
          imports: [
            %{type: :use, module: "Phoenix.LiveView", line: 2},
            %{type: :use, module: "Broken", line: 3}
          ]
        }
      }

      assert ModuleImports.by_module(asts) == %{}
    end

    test "no files, no imports" do
      assert ModuleImports.by_module(%{}) == %{}
    end
  end

  describe "expand_local_calls/2" do
    test "a local call also reaches the imported modules that may provide it" do
      imports = %{
        "Page" => [
          %{module: "App.Helpers", only: nil},
          %{module: "App.Format", only: ["short/2"]}
        ]
      }

      called =
        MapSet.new([
          {"Page", :local, "short", 2},
          {"Page", :local, "long", 1},
          {"Other", :local, "short", 2},
          {"Remote", "call", 0}
        ])

      expanded = ModuleImports.expand_local_calls(called, imports)

      assert {"App.Helpers", "short", 2} in expanded
      assert {"App.Format", "short", 2} in expanded
      assert {"App.Helpers", "long", 1} in expanded
      refute {"App.Format", "long", 1} in expanded
      assert MapSet.subset?(called, expanded)
      assert MapSet.size(expanded) == MapSet.size(called) + 3
    end

    test "without imports the calls are unchanged" do
      called = MapSet.new([{"Page", :local, "x", 0}])
      assert ModuleImports.expand_local_calls(called, %{}) == called
      assert ModuleImports.expand_local_calls(MapSet.new(), %{"P" => []}) == MapSet.new()
    end
  end

  describe "providers/2" do
    test "modules that may provide a name, at any arity" do
      imports = [
        %{module: "A", only: nil},
        %{module: "B", only: ["badge/1"]},
        %{module: "C", only: ["badges/1"]}
      ]

      assert ModuleImports.providers(imports, "badge") == ["A", "B"]
      assert ModuleImports.providers([], "badge") == []
    end
  end
end
