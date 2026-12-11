defmodule Giulia.Context.Store.FormatterTest do
  use ExUnit.Case, async: false

  alias Giulia.Context.Store
  alias Giulia.Context.Store.Formatter

  @test_path "/tmp/formatter_test_#{:rand.uniform(10000)}"

  setup do
    # Table already exists from app supervisor — just seed data
    ast_data = %{
      modules: [%{name: "MyApp.Worker", line: 1, moduledoc: "Does work."}],
      functions: [
        %{name: :run, arity: 1, type: :def, line: 3},
        %{name: :stop, arity: 0, type: :def, line: 8},
        %{name: :internal, arity: 0, type: :defp, line: 12}
      ],
      imports: [],
      types: [],
      specs: [%{function: :run, arity: 1, spec: "run(term()) :: :ok", line: 2}],
      callbacks: [],
      optional_callbacks: [],
      structs: [],
      docs: [],
      line_count: 15,
      complexity: 2
    }

    Store.put_ast(@test_path, "lib/my_app/worker.ex", ast_data)

    on_exit(fn -> Store.clear_asts(@test_path) end)

    %{path: @test_path}
  end

  describe "project_summary/1" do
    test "includes module and function info", %{path: path} do
      summary = Formatter.project_summary(path)
      assert summary =~ "PROJECT INDEX"
      assert summary =~ "MyApp.Worker"
      assert summary =~ "run/1"
      assert summary =~ "stop/0"
      # Private functions should not appear in summary (only public)
      refute summary =~ "internal/0"
    end

    test "includes counts", %{path: path} do
      summary = Formatter.project_summary(path)
      assert summary =~ "Files: 1"
      assert summary =~ "Modules: 1"
      assert summary =~ "Functions: 3"
    end
  end

  describe "module_details/2" do
    test "returns detailed module info", %{path: path} do
      details = Formatter.module_details(path, "MyApp.Worker")
      assert details =~ "MyApp.Worker"
      assert details =~ "worker.ex"
      assert details =~ "Public functions"
      assert details =~ "Private functions"
      assert details =~ "run/1"
    end

    test "returns not found message for missing module", %{path: path} do
      result = Formatter.module_details(path, "Nope")
      assert result =~ "not found"
    end

    test "a module with no @behaviour and no implementers has neither section", %{path: path} do
      details = Formatter.module_details(path, "MyApp.Worker")
      refute details =~ "Behaviours:"
      refute details =~ "Implementers:"
    end
  end

  # Protects gap 12: module_details names what a module implements and,
  # for a behaviour, who implements it — from @behaviour only, never `use`.
  describe "module_details/2 behaviours and implementers" do
    setup %{path: path} do
      put = fn file, modules, imports ->
        Store.put_ast(path, file, %{
          modules: Enum.map(modules, &%{name: &1, line: 1, moduledoc: nil}),
          functions: [],
          imports: imports,
          types: [],
          specs: [],
          callbacks: [],
          optional_callbacks: [],
          structs: [],
          docs: []
        })
      end

      put.("lib/keychain.ex", ["App.Keychain"], [])

      put.("lib/keychain/ets.ex", ["App.Keychain.ETS"], [
        %{type: :behaviour, module: "App.Keychain", line: 2},
        %{type: :behaviour, module: "GenServer", line: 3}
      ])

      # Short name resolved through the file's alias.
      put.("lib/keychain/mem.ex", ["App.Keychain.Mem", "App.Keychain.Mem.Helper"], [
        %{type: :alias, module: "App.Keychain", line: 2},
        %{type: :behaviour, module: "Keychain", line: 3}
      ])

      # `use` is not an implementation declaration.
      put.("lib/user.ex", ["App.User"], [%{type: :use, module: "App.Keychain", line: 2}])

      :ok
    end

    test "an implementer lists its behaviours, external ones included", %{path: path} do
      details = Formatter.module_details(path, "App.Keychain.ETS")
      assert details =~ "Behaviours: App.Keychain, GenServer"
      refute details =~ "Implementers:"
    end

    test "a short @behaviour name is resolved through the file's alias", %{path: path} do
      assert Formatter.module_details(path, "App.Keychain.Mem") =~ "Behaviours: App.Keychain\n"
    end

    test "a behaviour lists its implementers, sorted, without `use` modules", %{path: path} do
      details = Formatter.module_details(path, "App.Keychain")
      assert details =~ "Implementers: App.Keychain.ETS, App.Keychain.Mem\n"
      refute details =~ "App.User"
      refute details =~ "Behaviours:"
    end

    test "a file's @behaviour belongs to its first module, not later ones", %{path: path} do
      refute Formatter.module_details(path, "App.Keychain.Mem.Helper") =~ "Behaviours:"
    end

    test "a behaviour no indexed module implements has no implementers section", %{path: path} do
      refute Formatter.module_details(path, "App.User") =~ "Implementers:"
    end
  end
end
