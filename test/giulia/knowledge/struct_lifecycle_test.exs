defmodule Giulia.Knowledge.StructLifecycleTest do
  @moduledoc """
  `struct_lifecycle/2` credits each `%...{}` to the module that writes it:
  `%__MODULE__{}` and `%__MODULE__.Sub{}` name the enclosing module's
  struct, and a struct written in the second module of a file belongs to
  that module, not to the file's first one.
  """
  use ExUnit.Case, async: false

  alias Giulia.AST.Analysis
  alias Giulia.Context.Store, as: ContextStore
  alias Giulia.Knowledge.Insights

  @moduletag :tmp_dir

  @files %{
    "lib/shop/order.ex" => """
    defmodule Shop.Order do
      defstruct [:id, :lines]

      def new(id), do: %__MODULE__{id: id, lines: []}

      defmodule Line do
        defstruct [:sku]

        def new(sku), do: %__MODULE__{sku: sku}
      end

      def add(%__MODULE__{} = order, sku),
        do: %{order | lines: [%__MODULE__.Line{sku: sku} | order.lines]}
    end
    """,
    "lib/shop/helpers.ex" => """
    defmodule Shop.First do
      def noop, do: :ok
    end

    defmodule Shop.Billing do
      alias Shop.Order

      def total(%Order{lines: lines}), do: length(lines)
    end
    """,
    "lib/shop/unused.ex" => """
    defmodule Shop.Unused do
      defstruct [:x]
    end
    """
  }

  setup %{tmp_dir: dir} do
    if Process.whereis(ContextStore) == nil, do: start_supervised!({ContextStore, []})
    ContextStore.clear_asts(dir)
    on_exit(fn -> ContextStore.clear_asts(dir) end)

    for {rel, source} <- @files do
      path = Path.join(dir, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, source)
      {:ok, ast} = Sourceror.parse_string(source)
      ContextStore.put_ast(dir, path, Analysis.analyze(ast, source))
    end

    {:ok, %{structs: structs}} = Insights.struct_lifecycle(dir)
    %{by_struct: Map.new(structs, &{&1.struct, &1})}
  end

  test "%__MODULE__{} counts its own module as a user", %{by_struct: by_struct} do
    assert "Shop.Order" in by_struct["Shop.Order"].users
    assert by_struct["Shop.Order.Line"].users == ["Shop.Order", "Shop.Order.Line"]
  end

  test "%__MODULE__.Sub{} from the outer module is a leak into the nested struct",
       %{by_struct: by_struct} do
    assert by_struct["Shop.Order.Line"].logic_leaks == ["Shop.Order"]
  end

  test "a struct used in a file's second module is credited to that module",
       %{by_struct: by_struct} do
    order = by_struct["Shop.Order"]

    assert "Shop.Billing" in order.logic_leaks
    refute "Shop.First" in order.users
  end

  test "a struct nobody writes has no users", %{by_struct: by_struct} do
    assert %{users: [], user_count: 0, leak_count: 0} = by_struct["Shop.Unused"]
  end

  test "a struct filter that names no struct returns none", %{tmp_dir: dir} do
    assert {:ok, %{structs: [], count: 0}} = Insights.struct_lifecycle(dir, "Shop.Missing")
  end
end
