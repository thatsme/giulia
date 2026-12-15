defmodule Giulia.Knowledge.SingleImplTest do
  @moduledoc """
  `integrity` with `include_single_impl` lists each project behaviour with
  its implementer count and flags the behaviours exactly one module
  implements; without the option the report is unchanged.
  """
  use ExUnit.Case, async: false

  alias Giulia.AST.Analysis
  alias Giulia.Context.Store, as: ContextStore
  alias Giulia.Knowledge.Store

  @project "/test/single_impl_project"

  setup do
    ContextStore.clear_asts(@project)
    on_exit(fn -> ContextStore.clear_asts(@project) end)
    :ok
  end

  defp index(files) do
    Enum.each(files, fn {path, source} ->
      {:ok, ast} = Sourceror.parse_string(source)
      ContextStore.put_ast(@project, path, Analysis.analyze(ast, source))
    end)

    :ok = Store.rebuild(@project, ContextStore.all_asts(@project))
  end

  @codec """
  defmodule Codec do
    @callback encode(term()) :: binary()
    @callback decode(binary()) :: term()
  end
  """

  @json """
  defmodule Codec.Json do
    @behaviour Codec
    def encode(v), do: inspect(v)
    def decode(b), do: b
  end
  """

  @term """
  defmodule Codec.Term do
    @behaviour Codec
    def encode(v), do: :erlang.term_to_binary(v)
    def decode(b), do: :erlang.binary_to_term(b)
  end
  """

  @unused """
  defmodule Unused do
    @callback run() :: :ok
  end
  """

  @server """
  defmodule Server do
    use GenServer
    def init(state), do: {:ok, state}
  end
  """

  defp report(opts \\ [include_single_impl: true]) do
    {:ok, report} = Store.integrity_report(@project, opts)
    report
  end

  # Protects the detection: one implementer is flagged, with its callbacks.
  test "a behaviour with one implementer is single_impl" do
    index([{"lib/codec.ex", @codec}, {"lib/json.ex", @json}])

    assert %{
             behaviours: [%{behaviour: "Codec", implementer_count: 1, callbacks: 2}],
             single_impl: [%{behaviour: "Codec", implementer: "Codec.Json", callbacks: 2}]
           } = report()
  end

  test "a behaviour with two implementers is not single_impl" do
    index([{"lib/codec.ex", @codec}, {"lib/json.ex", @json}, {"lib/term.ex", @term}])

    assert %{behaviours: [%{behaviour: "Codec", implementer_count: 2}], single_impl: []} =
             report()
  end

  test "a behaviour nobody implements is counted, not single_impl" do
    index([{"lib/unused.ex", @unused}])

    assert %{behaviours: [%{behaviour: "Unused", implementer_count: 0}], single_impl: []} =
             report()
  end

  # External behaviours (GenServer) are not the project's abstractions.
  test "external behaviours are not listed" do
    index([{"lib/server.ex", @server}])
    assert %{behaviours: [], single_impl: []} = report()
  end

  test "without the option the report is unchanged" do
    index([{"lib/codec.ex", @codec}, {"lib/json.ex", @json}])

    for opts <- [[], [include_single_impl: false]] do
      refute Map.has_key?(report(opts), :single_impl)
      refute Map.has_key?(report(opts), :behaviours)
    end
  end

  test "the MCP tool passes the option through" do
    index([{"lib/codec.ex", @codec}, {"lib/json.ex", @json}])

    {:ok, mcp} =
      Giulia.MCP.Dispatch.Knowledge.integrity(%{
        "path" => @project,
        "include_single_impl" => "true"
      })

    assert mcp.single_impl == [%{behaviour: "Codec", implementer: "Codec.Json", callbacks: 2}]

    {:ok, without} = Giulia.MCP.Dispatch.Knowledge.integrity(%{"path" => @project})
    refute Map.has_key?(without, :single_impl)
  end
end
