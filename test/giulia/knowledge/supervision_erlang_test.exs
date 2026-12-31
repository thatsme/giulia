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

  describe "child specs built by a function of the module (build 319)" do
    defp sup(children, functions) do
      [decl] =
        extract_source("""
        defmodule App.Sup do
          @behaviour :supervisor
          alias App.Server.{Manager, Workers}
          alias App.Pool, as: P

          def init(name) do
            base = [worker(App.Cache, [name])]
            {:ok, {%{strategy: :one_for_one}, #{children}}}
          end

          #{functions}
        end
        """)

      {Enum.map(decl.children, & &1.key), decl.children_unresolved}
    end

    @worker "defp worker(module, args), do: %{id: module, start: {module, :start_link, args}}"
    @observed """
    defp observed(%{id: id, start: {m, _, _} = mfa} = spec) do
      spec
      |> Map.put(:start, {App.Observer, :start_child, [__MODULE__, id, mfa]})
      |> Map.put_new(:modules, [m])
    end
    """

    test "a function that is one expression is read with its arguments" do
      assert sup("[worker(Manager, []), worker(P, [])]", @worker) ==
               {["App.Server.Manager", "App.Pool"], false}
    end

    # The observer starts the child; the child is still the module it was given.
    test "a function that adds to a spec leaves its module, on one entry or on all" do
      children = "[observed(worker(P, [])) | Enum.map(base, &observed/1)]"
      assert sup(children, @worker <> "\n" <> @observed) == {["App.Pool", "App.Cache"], false}

      piped = "base |> Enum.concat([%{id: Workers, start: {Workers, :start_link, []}}])"
      assert sup(piped, @worker) == {["App.Cache", "App.Server.Workers"], false}
    end

    test "Mod.child_spec(args) is a child of Mod" do
      assert sup("[P.child_spec(name), Registry.child_spec(keys: :unique, name: App.Reg)]", "") ==
               {["App.Pool", "App.Reg"], false}
    end

    # The reported defect: these gave an empty list and no mark.
    test "an entry that cannot be read marks the list, beside those that were read" do
      assert sup("[P, build(name)]", "") == {["App.Pool"], true}
      assert sup("[P, P.registry_spec()]", "") == {["App.Pool"], true}
      assert sup("Enum.map(base, fn s -> s end)", @worker) == {[], true}

      clauses = "defp build(:a), do: App.A\ndefp build(_), do: App.B"
      assert sup("[P, build(name)]", clauses) == {["App.Pool"], true}
    end

    test "a function that calls itself ends, as unread" do
      assert sup("[loop(name)]", "defp loop(x), do: loop(x)") == {[], true}
    end

    test "a function that changes restart is not passed over" do
      temporary = "defp temporary(spec), do: Map.put(spec, :restart, :temporary)"
      assert sup("[temporary(P)]", temporary) == {[], true}
    end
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
