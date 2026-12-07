defmodule Giulia.Knowledge.BehaviourCoverageTest do
  @moduledoc """
  Behaviour reporting over real extraction output: `/stats` counts the
  modules that declare `@callback`, and `/integrity` states how many
  behaviours and implementer pairs it checked, so `consistent` over
  nothing is distinguishable from a real check. Module details return
  the full moduledoc.
  """
  use ExUnit.Case, async: false

  alias Giulia.AST.Analysis
  alias Giulia.Context.Store, as: ContextStore
  alias Giulia.Context.Store.Formatter
  alias Giulia.Knowledge.Store

  @project "/test/behaviour_coverage_project"

  setup do
    if Process.whereis(ContextStore) == nil, do: start_supervised!({ContextStore, []})
    if Process.whereis(Store) == nil, do: start_supervised!({Store, []})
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
    @callback encode(value) :: binary() when value: term()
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

  test "stats counts each module that declares @callback" do
    index([{"lib/codec.ex", @codec}, {"lib/json.ex", @json}])
    assert Store.stats(@project).type_counts.behaviours == 1
  end

  test "stats counts zero behaviours for a project without @callback" do
    index([{"lib/json.ex", @json}])
    assert Store.stats(@project).type_counts.behaviours == 0
  end

  test "integrity reports what it checked alongside a consistent status" do
    index([{"lib/codec.ex", @codec}, {"lib/json.ex", @json}])

    assert {:ok, %{status: "consistent", behaviours_checked: 1, implementers_checked: 1}} =
             Store.integrity_report(@project)
  end

  test "a when-clause callback the implementer lacks is a fracture" do
    partial = """
    defmodule Codec.Partial do
      @behaviour Codec
      def decode(b), do: b
    end
    """

    index([{"lib/codec.ex", @codec}, {"lib/partial.ex", partial}])

    assert {:ok, %{status: "fractured", fractures: [fracture], implementers_checked: 1}} =
             Store.integrity_report(@project)

    assert [%{implementer: "Codec.Partial", missing: ["encode/1"]}] = fracture.fractures
  end

  test "integrity over a project with no behaviours checks nothing" do
    index([{"lib/json.ex", @json}])

    assert {:ok, %{status: "consistent", behaviours_checked: 0, implementers_checked: 0}} =
             Store.integrity_report(@project)
  end

  test "callbacks of the second module in a file are attributed to it" do
    two = """
    defmodule Helpers do
      def noop, do: :ok
    end

    defmodule Sink do
      @callback write(term()) :: :ok
    end
    """

    index([{"lib/two.ex", two}])

    assert {:ok, %{behaviours_checked: 1}} = Store.integrity_report(@project)
    assert Formatter.module_details(@project, "Sink") =~ "Callbacks: write/1"
    refute Formatter.module_details(@project, "Helpers") =~ "Callbacks:"
  end

  test "module details return the full moduledoc" do
    long = String.duplicate("word ", 80)
    index([{"lib/doc.ex", "defmodule Doc do\n  @moduledoc \"#{long}end-marker\"\nend\n"}])

    details = Formatter.module_details(@project, "Doc")
    assert details =~ "end-marker"
    refute details =~ "..."
  end

  test "module details of a @moduledoc false module omit the section" do
    index([{"lib/hidden.ex", "defmodule Hidden do\n  @moduledoc false\nend\n"}])

    details = Formatter.module_details(@project, "Hidden")
    refute details =~ "Moduledoc:"
  end
end
