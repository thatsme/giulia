defmodule Giulia.Knowledge.SupervisionErlangTest do
  @moduledoc """
  Supervisors written against the Erlang `:supervisor` behaviour declare
  their tree as the `{:ok, {flags, child_specs}}` returned by `init/1`,
  with no `Supervisor.start_link/2` or `Supervisor.init/2` call site.
  Before this extraction they produced no declaration at all.
  """
  use ExUnit.Case, async: true

  alias Giulia.Knowledge.Supervision

  defp extract_source(source) do
    path =
      Path.join(System.tmp_dir!(), "supervision_erl_#{System.unique_integer([:positive])}.ex")

    File.write!(path, source)

    try do
      Supervision.extract(%{path => %{}})
    after
      File.rm(path)
    end
  end

  test "map flags and map child specs" do
    [decl] =
      extract_source("""
      defmodule App.Sup do
        @behaviour :supervisor

        def start_link(arg), do: :supervisor.start_link(__MODULE__, arg)

        @impl true
        def init(_arg) do
          children = [
            %{id: App.Cache, start: {App.Cache, :start_link, []}},
            %{id: App.Writer, start: {App.Writer, :start_link, []}, restart: :transient}
          ]

          {:ok, {%{strategy: :one_for_all, intensity: 3, period: 5}, children}}
        end
      end
      """)

    assert decl.key == "App.Sup"
    assert decl.strategy == "one_for_all"
    refute decl.children_unresolved

    assert Enum.map(decl.children, &{&1.key, &1.restart}) ==
             [{"App.Cache", :unknown}, {"App.Writer", :transient}]
  end

  test "legacy tuple flags and six-element tuple child specs" do
    [decl] =
      extract_source("""
      defmodule Legacy.Sup do
        @behaviour :supervisor

        def init([]) do
          {:ok,
           {{:rest_for_one, 1, 5},
            [{:worker, {Legacy.Worker, :start_link, []}, :permanent, 5000, :worker, [Legacy.Worker]}]}}
        end
      end
      """)

    assert decl.strategy == "rest_for_one"
    assert [%{key: "Legacy.Worker", restart: :permanent}] = decl.children
  end

  test "map flags without a strategy default to one_for_one" do
    [decl] =
      extract_source("""
      defmodule Default.Sup do
        @behaviour :supervisor
        def init(_), do: {:ok, {%{}, []}}
      end
      """)

    assert decl.strategy == "one_for_one"
    assert decl.children == []
  end

  test "a child list built by a function call is flagged unresolved, with no children" do
    [decl] =
      extract_source("""
      defmodule Dyn.Sup do
        @behaviour :supervisor
        def init(_), do: {:ok, {%{strategy: :one_for_one}, build_children()}}
        defp build_children, do: []
      end
      """)

    assert decl.children_unresolved
    assert decl.children == []
  end

  test "an {:ok, {a, b}} pattern inside init/1 is not read as the returned spec" do
    [decl] =
      extract_source("""
      defmodule Cfg.Sup do
        @behaviour :supervisor

        def init(arg) do
          case lookup(arg) do
            {:ok, {_host, _port}} -> :ok
            :error -> :ok
          end

          {:ok, {%{strategy: :one_for_one}, [%{id: Cfg.Conn, start: {Cfg.Conn, :start_link, []}}]}}
        end
      end
      """)

    refute decl.children_unresolved
    assert [%{key: "Cfg.Conn"}] = decl.children
  end

  test "a GenServer whose init returns {:ok, {a, b}} is not a supervisor" do
    assert extract_source("""
           defmodule NotSup do
             use GenServer
             def init(_), do: {:ok, {%{strategy: :one_for_one}, []}}
           end
           """) == []
  end
end
