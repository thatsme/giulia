defmodule Giulia.Knowledge.CallSitesTest do
  @moduledoc """
  Call sites of library functions are found whatever their formatting, and
  the requested argument is either resolved to its value or reported
  unresolved with a reason — never silently dropped.
  """
  use ExUnit.Case, async: true

  alias Giulia.Knowledge.CallSites

  defp find(source, mfa, position \\ 0) do
    {:ok, patterns} = CallSites.parse_patterns(mfa)
    CallSites.find([{"test/x_test.exs", source}], patterns, position)
  end

  defp args(result), do: Enum.map(result.sites, &{&1.line, &1.argument})

  @source """
  defmodule Proj.XTest do
    use ExUnit.Case
    alias Proj.Server.RanchProtocol, as: RP
    @m Proj.Server.RanchProtocol

    test "piped, split across lines, through an attribute" do
      {@m, Proj.Server}
      |> :ranch.procs(:connections)
    end

    test "first argument on its own line, through as:" do
      :ranch.get_port(
        RP
      )
    end

    test "variable bound in the block, then __MODULE__" do
      ref = {@m, :listener}
      :ranch.stop_listener(ref)
      :ranch.info(__MODULE__)
    end

    test "unresolvable arguments", %{ref: ctx_ref} do
      {a, _b} = make()
      :ranch.info(ctx_ref)
      :ranch.info(a)
      :ranch.info(make())
      :ranch.info(missing)
    end

    def helper(sup), do: :supervisor.which_children(sup)
    defp make, do: {1, 2}

    defmacro m do
      quote do: :ranch.info(:in_quote)
    end
  end
  """

  test "every site is found and its first argument resolved or explained" do
    result = find(@source, ":ranch.*")

    assert [
             {8, %{resolved: true, value: "{Proj.Server.RanchProtocol, Proj.Server}"}},
             {12, %{resolved: true, value: "Proj.Server.RanchProtocol"}},
             {19, %{resolved: true, value: "{Proj.Server.RanchProtocol, :listener}"}},
             {20, %{resolved: true, value: "Proj.XTest"}},
             {25, %{resolved: false, reason: "parameter: ctx_ref comes from the test context"}},
             {26,
              %{resolved: false, reason: "destructured: variable a is bound by a pattern match"}},
             {27, %{resolved: false, reason: "expression: make()"}},
             {28, %{resolved: false, reason: "unbound: variable missing has no binding in scope"}}
           ] = args(result)

    assert result.total == 8 and result.resolved == 4 and result.unresolved == 4

    assert result.unresolved_by_reason == %{
             "parameter" => 1,
             "destructured" => 1,
             "expression" => 1,
             "unbound" => 1
           }

    assert Enum.any?(result.notes, &(&1 =~ "not complete"))
  end

  test "a piped site spans from the piped value to the call" do
    [site | _] = find(@source, ":ranch.procs/2").sites

    assert %{start_line: 7, line: 8, piped: true, call: ":ranch.procs/2"} = site
    assert site.text == "{@m, Proj.Server} |> :ranch.procs(:connections)"
  end

  test "patterns filter by module, function and arity" do
    assert find(@source, ":ranch.procs/2").total == 1
    assert find(@source, ":ranch.procs/1").total == 0
    assert find(@source, ":ranch.info").total == 5

    assert [%{argument: %{reason: "parameter: sup is a function parameter"}}] =
             find(@source, ":supervisor.which_children/1").sites
  end

  # A capture names the function, so an answer without it is not complete.
  test "captures are sites of the captured arity, with no argument" do
    source = """
    defmodule Proj.Y do
      alias Proj.Cart
      import Proj.Cart, only: [total: 1]
      def a(l), do: Enum.map(l, &Cart.add/1)
      def b(l), do: Enum.map(l, &Cart.add(&1))
      def c(l), do: Enum.map(l, &total/1)
      def d(l), do: Enum.map(l, &(&1.size / 2))
    end
    """

    result = find(source, "Proj.Cart.add/1,Proj.Cart.total")

    assert Enum.map(result.sites, &{&1.line, &1.call, &1.form}) == [
             {4, "Proj.Cart.add/1", "capture"},
             {5, "Proj.Cart.add/1", "remote"},
             {6, "Proj.Cart.total/1", "capture"}
           ]

    assert "capture: " <> _ = hd(result.sites).argument.reason
    assert result.unresolved_by_reason["capture"] == 2
    assert find(source, "Proj.Cart.add/0").total == 0
  end

  test "another argument position, and a position the call does not have" do
    assert [%{argument: %{resolved: true, value: ":connections"}}] =
             find(@source, ":ranch.procs/2", 1).sites

    assert [%{argument: %{resolved: false, reason: "absent: the call has 2 arguments"}}] =
             find(@source, ":ranch.procs/2", 5).sites
  end

  test "an Elixir module through an alias" do
    source = """
    defmodule P do
      alias Proj.Sup
      def r, do: Supervisor.which_children(Sup)
    end
    """

    assert [%{call: "Supervisor.which_children/1", argument: %{value: "Proj.Sup"}}] =
             find(source, "Supervisor.*").sites
  end

  describe "unqualified calls (calibration: with_child_stopped/4, server_api_down_test.exs:107)" do
    @unqualified """
    defmodule Contract.DownTest do
      use ExUnit.Case
      import Proj.Helpers, only: [stop_all: 1]

      test "first argument on its own line" do
        with_child_stopped(
          Proj.Root,
          Proj.Sup,
          [],
          fn -> :ok end
        )

        stop_all(Proj.Root)
      end

      defp with_child_stopped(sup, _module, _names, fun), do: {sup, fun.()}
    end
    """

    test "an unqualified call to a private function of the module is a site" do
      assert [%{line: 6, end_line: 11, call: "Contract.DownTest.with_child_stopped/4"} = site] =
               find(@unqualified, "Contract.DownTest.with_child_stopped/4").sites

      assert site.argument == %{resolved: true, value: "Proj.Root", via: ["alias"]}
    end

    test "an unqualified call to an imported function is a site" do
      assert [%{line: 13, call: "Proj.Helpers.stop_all/1"}] =
               find(@unqualified, "Proj.Helpers.stop_all/1").sites
    end

    test "an empty answer says what is not seen, never a bare zero" do
      assert %{total: 0, notes: [note]} = find(@unqualified, "Proj.Nowhere.nothing/1")
      assert note =~ "No call sites matched"
    end
  end

  describe "calls the walk used to miss or invent (build 319)" do
    defp calls(result), do: Enum.map(result.sites, &{&1.line, &1.call})

    # The result of the call is read by a field: the call is on the left of a dot.
    test "a call followed by a field or by another call is a site" do
      source = """
      defmodule Shop.CartTest do
        test "x" do
          assert Shop.Cart.info(1).total == 2
          Shop.Cart.info(1).items.first
          Shop.Cart.builder().run(3)
        end
      end
      """

      assert calls(find(source, "Shop.Cart.*")) == [
               {3, "Shop.Cart.info/1"},
               {4, "Shop.Cart.info/1"},
               {5, "Shop.Cart.builder/0"}
             ]
    end

    test "a call on an attribute that holds a module is a site, whatever its formatting" do
      source = """
      defmodule Shop.CartTest do
        alias Shop.Cart, as: C
        @m C
        @erl :ranch
        @list [C]

        test "x" do
          @m.add(1)
          2 |> @m.add()
          Enum.map([3], &@m.add/1)
          @erl.info()
          @list.add(4)
          @unset.add(5)
        end
      end
      """

      result = find(source, "Shop.Cart.add,:ranch.info")

      assert calls(result) == [
               {8, "Shop.Cart.add/1"},
               {9, "Shop.Cart.add/1"},
               {10, "Shop.Cart.add/1"},
               {11, ":ranch.info/0"}
             ]
    end

    test "a typespec is not a call" do
      source = """
      defmodule Shop.Cart do
        @spec total(term()) :: integer()
        @callback total(term()) :: integer()
        @doc "total"
        @limit total([])
        def total(items), do: items
      end
      """

      assert calls(find(source, "Shop.Cart.total")) == [{5, "Shop.Cart.total/1"}]
    end

    test "guards, patterns and default values of a function head are sites" do
      source = """
      defmodule Shop.Cart do
        defguardp is_id(id) when is_integer(id)
        defguard is_item(item) when is_id(item)
        defp limit, do: 3
        def get(id, max \\\\ limit()) when is_id(id) and max > 0, do: id
      end
      """

      assert calls(find(source, "Shop.Cart.is_id/1,Shop.Cart.limit/0")) == [
               {3, "Shop.Cart.is_id/1"},
               {5, "Shop.Cart.limit/0"},
               {5, "Shop.Cart.is_id/1"}
             ]
    end

    # In the AST operators, maps and module names are calls too.
    test "Mod.* counts the functions Mod defines, not operators and syntax" do
      source = """
      defmodule Shop.Cart do
        import Shop.Money

        def total(items) do
          if items == [], do: %{sum: 0 + 1}, else: {sum(items), format(1), Shop.Tax}
        end

        defp sum([head | _]), do: head
      end
      """

      assert calls(find(source, "Shop.Cart.*")) == [{5, "Shop.Cart.sum/1"}]
      assert calls(find(source, "Shop.Money.*")) == [{5, "Shop.Money.format/1"}]
    end
  end

  describe "files outside the index" do
    setup do
      dir = Path.join(System.tmp_dir!(), "giulia_sites_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(dir) end)

      for {file, source} <- [
            {"mix.exs", ""},
            {"lib/a.ex", "defmodule A do\n  def f, do: B.g(1)\nend\n"},
            {"interop/s.exs", "B.g(2)\n"},
            {"test/old.erl", "-module(old).\n"}
          ] do
        path = Path.join(dir, file)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, source)
      end

      path = Path.join(dir, "lib/a.ex")
      {:ok, data} = Giulia.AST.Processor.analyze_file(path)
      Giulia.Context.Store.put_ast(dir, path, data)
      %{dir: dir}
    end

    test "the answer counts the tracked files it did not read", %{dir: dir} do
      {_, 0} = System.cmd("git", ["init", "-q", dir])
      {_, 0} = System.cmd("git", ["-C", dir, "add", "."])

      {:ok, result} = CallSites.check_project(dir, %{"mfa" => "B.g"})

      assert result.total == 1

      assert result.not_scanned == [
               %{folder: ".", files: 1},
               %{folder: "interop", files: 1},
               %{folder: "test", files: 1}
             ]

      assert Enum.any?(result.notes, &(&1 =~ "interop: 1, test: 1"))
    end

    test "without a Git repository it says that it does not know", %{dir: dir} do
      {:ok, result} = CallSites.check_project(dir, %{"mfa" => "B.g"})
      assert result.not_scanned == nil
      assert result.total == 1
    end
  end

  describe "adversarial input" do
    test "invalid and empty patterns are errors" do
      assert {:error, "missing mfa"} = CallSites.parse_patterns(nil)
      assert {:error, "missing mfa"} = CallSites.parse_patterns(" , ")
      assert {:error, "invalid mfa pattern: ranch"} = CallSites.parse_patterns("ranch")
    end

    test "a file that does not parse is listed, not silently dropped" do
      {:ok, patterns} = CallSites.parse_patterns(":ranch.*")
      result = CallSites.find([{"bad.ex", "defmodule X do\n  def f(\n"}], patterns, 0)

      assert result.files_skipped == [%{path: "bad.ex", reason: "parse_error"}]
      assert Enum.any?(result.notes, &(&1 =~ "could not be analysed"))
    end

    test "no files and no sites give an empty result that says so" do
      {:ok, patterns} = CallSites.parse_patterns(":ranch.*")
      assert %{total: 0, unresolved: 0, notes: [note]} = CallSites.find([], patterns, 0)
      assert note =~ "No call sites matched"
    end
  end
end
