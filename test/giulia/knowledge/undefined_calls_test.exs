defmodule Giulia.Knowledge.UndefinedCallsTest do
  @moduledoc """
  Source-route undefined-call classification. A finding must mean the call
  cannot resolve; anything a `use`, a non-project import, a computed
  definition or `@before_compile` could explain must be unverified with
  that cause, never a finding and never silently resolved.
  """
  use ExUnit.Case, async: true

  alias Giulia.Knowledge.UndefinedCalls

  defp check(files), do: UndefinedCalls.check_sources(files)
  defp calls(report), do: Enum.map(report.findings, & &1.call)
  defp reasons(report), do: Map.new(report.unverified, &{&1.reason, &1})

  @util """
  defmodule Proj.Util do
    def a(x), do: x
    def b(x, y \\\\ 1), do: {x, y}
    defp hidden(x), do: x
    def uses_hidden(x), do: hidden(x)
  end
  """

  describe "resolution" do
    test "locals, Kernel, special forms, pipes, captures and defaults resolve" do
      report =
        check([
          {"lib/m.ex",
           """
           defmodule Proj.M do
             @spec run(term()) :: my_type()
             @type my_type :: term()
             def run(x \\\\ default()) when is_integer(x) do
               y = x |> helper(2) |> Enum.map(&helper/2)
               f = &helper(&1, 1)
               <<_::binary-size(4), _rest::binary>> = "abcdefgh"
               if y, do: raise("x"), else: {f, Kernel.inspect(x)}
             end

             defp helper(a, b), do: {a, b}
             defp default, do: 1
           end
           """}
        ])

      assert report.findings == []
      assert report.calls_unverified == 0
      assert report.calls_checked > 0
    end

    test "bitstring generators: segment types are not calls, the source is" do
      report =
        check([
          {"lib/m.ex",
           """
           defmodule Proj.M do
             def chunks(data, n) do
               for <<block::binary-size(n) <- source(data)>>, into: <<>>, do: block
             end

             defp source(d), do: d
           end
           """}
        ])

      assert report.findings == []
      assert report.calls_unverified == 0
    end

    test "a missing local function is a finding with its source line" do
      report =
        check([
          {"lib/m.ex",
           """
           defmodule Proj.M do
             def run(x), do: gone(x)
           end
           """}
        ])

      assert [%{call: "gone/1", line: 2, reason: "no function named gone", text: text}] =
               report.findings

      assert text == "def run(x), do: gone(x)"
    end

    test "a wrong arity names the defined arities; default arguments count" do
      report =
        check([
          {"lib/util.ex", @util},
          {"lib/m.ex",
           """
           defmodule Proj.M do
             alias Proj.Util, as: U
             def ok, do: {U.b(1), U.b(1, 2)}
             def bad, do: U.a(1, 2)
           end
           """}
        ])

      assert [%{call: "Proj.Util.a/2", reason: "a defined with arity 1, called with 2"}] =
               report.findings
    end

    test "a remote call to a private function is a finding" do
      report =
        check([
          {"lib/util.ex", @util},
          {"lib/m.ex", "defmodule Proj.M do\n  def r, do: Proj.Util.hidden(1)\nend\n"}
        ])

      assert [%{call: "Proj.Util.hidden/1", reason: "Proj.Util.hidden/1 is private"}] =
               report.findings
    end

    test "calls into modules outside the project are not checked" do
      report = check([{"lib/m.ex", "defmodule Proj.M do\n  def r, do: Enum.nope(1)\nend\n"}])
      assert report.findings == []
      assert report.calls_checked == 0
    end

    test "code inside quote is not checked, but unquoted expressions are" do
      report =
        check([
          {"lib/m.ex",
           """
           defmodule Proj.M do
             defmacro m(x) do
               quote do
                 not_here(unquote(missing(x)))
               end
             end
           end
           """}
        ])

      assert calls(report) == ["missing/1"]
    end

    test "__MODULE__ calls resolve against the enclosing module" do
      report =
        check([
          {"lib/m.ex",
           """
           defmodule Proj.M do
             def a, do: __MODULE__.b()
             def b, do: __MODULE__.c()
           end
           """}
        ])

      assert calls(report) == ["Proj.M.c/0"]
    end
  end

  describe "imports" do
    test "project imports resolve and honour only:" do
      report =
        check([
          {"lib/util.ex", @util},
          {"lib/m.ex",
           """
           defmodule Proj.M do
             import Proj.Util, only: [a: 1]
             def r, do: {a(1), b(1)}
           end
           """}
        ])

      assert calls(report) == ["b/1"]
    end

    test "Elixir/OTP imports resolve through their exports, which are complete" do
      report =
        check([
          {"lib/m.ex",
           """
           defmodule Proj.M do
             import Bitwise
             import :math, only: [pi: 0]
             def r, do: {band(1, 2), pi(), bnope(1)}
           end
           """}
        ])

      assert [%{call: "bnope/1", reason: "no function named bnope"}] = report.findings
      assert report.calls_unverified == 0
    end

    test "a dependency import is unverified unless its only: is literal" do
      report =
        check([
          {"lib/m.ex",
           """
           defmodule Proj.M do
             import Jason
             import Plug.Conn, only: [put_status: 2]
             def r(c), do: {encode!(1), put_status(c, 200)}
           end
           """}
        ])

      assert report.findings == []
      assert %{"import Jason" => %{calls: 1, only_cause: 1}} = reasons(report)
      assert report.calls_unverified == 1
    end

    test "a function-local import applies to that function only" do
      report =
        check([
          {"lib/util.ex", @util},
          {"lib/m.ex",
           """
           defmodule Proj.M do
             def with_import do
               import Proj.Util
               a(1)
             end

             def without_import, do: a(1)
           end
           """}
        ])

      assert [%{call: "a/1", line: 7}] = report.findings
    end
  end

  describe "gaps" do
    test "use of a dependency makes otherwise unknown calls unverified, never findings" do
      report =
        check([
          {"lib/r.ex",
           """
           defmodule Proj.Router do
             use Plug.Router
             plug(:match)
           end
           """}
        ])

      assert report.findings == []
      assert %{"use Plug.Router" => %{calls: 1, only_cause: 1}} = reasons(report)
      assert Enum.any?(report.notes, &(&1 =~ "not clean"))
    end

    test "a remote call into a module that uses a dependency is unverified" do
      report =
        check([
          {"lib/s.ex", "defmodule Proj.S do\n  use Plug.Builder\nend\n"},
          {"lib/m.ex", "defmodule Proj.M do\n  def r, do: Proj.S.call(1, 2)\nend\n"}
        ])

      assert report.findings == []
      assert %{"use Plug.Builder" => %{calls: 1}} = reasons(report)
    end

    test "computed definitions make calls unverified" do
      report =
        check([
          {"lib/c.ex",
           """
           defmodule Proj.C do
             for name <- [:x, :y], do: def(unquote(name)(), do: 1)
             def r, do: x()
           end
           """},
          {"lib/m.ex", "defmodule Proj.M do\n  def r, do: Proj.C.y()\nend\n"}
        ])

      assert report.findings == []
      assert %{"computed_def Proj.C" => %{calls: 2}} = reasons(report)
    end

    test "@before_compile of an unknown module makes unknown calls unverified" do
      report =
        check([
          {"lib/m.ex",
           """
           defmodule Proj.M do
             @before_compile Proj.Hooks
             def r, do: injected()
           end
           """}
        ])

      assert %{"before_compile Proj.Hooks" => %{calls: 1}} = reasons(report)
    end

    test "a gap in an unrelated module does not hide a finding" do
      report =
        check([
          {"lib/s.ex", "defmodule Proj.S do\n  use Plug.Builder\nend\n"},
          {"lib/m.ex", "defmodule Proj.M do\n  def r, do: gone()\nend\n"}
        ])

      assert calls(report) == ["gone/0"]
    end
  end

  describe "use expansion" do
    test "use ExUnit.Case brings test, describe, setup, assertions; a missing call is a finding" do
      report =
        check([
          {"test/m_test.exs",
           """
           defmodule Proj.MTest do
             use ExUnit.Case, async: true
             import ExUnit.CaptureLog

             setup do
               {:ok, x: 1}
             end

             describe "x" do
               test "y", %{x: x} do
                 assert x == 1
                 refute capture_log(fn -> :ok end) == "boom"
                 gone(x)
               end
             end
           end
           """}
        ])

      assert [%{call: "gone/1", line: 13, path: "test/m_test.exs"}] = report.findings
      assert report.calls_unverified == 0
    end

    test "use GenServer defines child_spec/1 and the default callbacks" do
      report =
        check([
          {"lib/s.ex", "defmodule Proj.S do\n  use GenServer\nend\n"},
          {"lib/m.ex",
           "defmodule Proj.M do\n  def r, do: {Proj.S.child_spec([]), Proj.S.terminate(1, 2), Proj.S.nope()}\nend\n"}
        ])

      assert calls(report) == ["Proj.S.nope/0"]
    end

    @dsl """
    defmodule Proj.DSL do
      alias Proj.Util

      defmacro __using__(_opts) do
        quote do
          import Util
          import unquote(__MODULE__)
          def injected, do: :ok
        end
      end

      def dsl_helper, do: :ok
    end
    """

    test "a project __using__ brings its imports and definitions (alias hygiene, unquote(__MODULE__))" do
      report =
        check([
          {"lib/util.ex", @util},
          {"lib/dsl.ex", @dsl},
          {"lib/user.ex",
           """
           defmodule Proj.User do
             use Proj.DSL
             def r, do: {a(1), dsl_helper(), injected(), nope()}
           end
           """},
          {"lib/m.ex", "defmodule Proj.M do\n  def r, do: Proj.User.injected()\nend\n"}
        ])

      assert calls(report) == ["nope/0"]
      assert report.calls_unverified == 0
    end

    test "a project ExUnit.CaseTemplate brings ExUnit.Case and its using blocks" do
      report =
        check([
          {"lib/util.ex", @util},
          {"test/support/case.ex",
           """
           defmodule Proj.Case do
             use ExUnit.CaseTemplate

             using do
               quote do
                 import Proj.Util
               end
             end
           end
           """},
          {"test/t_test.exs",
           """
           defmodule Proj.TTest do
             use Proj.Case
             test "t" do
               assert a(1) == 1
               gone()
             end
           end
           """}
        ])

      assert calls(report) == ["gone/0"]
      assert report.calls_unverified == 0
    end

    test "a __using__ without quote, or with a statement-level unquote, is a gap" do
      report =
        check([
          {"lib/web.ex",
           """
           defmodule Proj.Web do
             def controller, do: quote(do: import(Proj.Util))
             defmacro __using__(which), do: apply(__MODULE__, which, [])
           end
           """},
          {"lib/dyn.ex",
           """
           defmodule Proj.Dyn do
             defmacro __using__(opts) do
               quote do
                 unquote(opts[:extra])
               end
             end
           end
           """},
          {"lib/u.ex",
           """
           defmodule Proj.U1 do
             use Proj.Web, :controller
             def r, do: x()
           end

           defmodule Proj.U2 do
             use Proj.Dyn
             def r, do: y()
           end
           """}
        ])

      assert report.findings == []

      assert %{"use Proj.Web" => %{calls: 1}, "unquote_in_using Proj.Dyn" => %{calls: 1}} =
               reasons(report)
    end

    test "a project @before_compile hook brings its definitions" do
      report =
        check([
          {"lib/hooks.ex",
           """
           defmodule Proj.Hooks do
             defmacro __before_compile__(_env) do
               quote do
                 def injected, do: :ok
               end
             end
           end
           """},
          {"lib/m.ex",
           """
           defmodule Proj.M do
             @before_compile Proj.Hooks
             def r, do: {injected(), nope()}
           end
           """}
        ])

      assert calls(report) == ["nope/0"]
    end

    test "a failed expansion marks the module incomplete, never skips it silently" do
      failing = fn
        "ExUnit.Case", _opts, _timeout ->
          {:error, "timed out after 5000 ms"}

        name, opts, timeout ->
          Giulia.Knowledge.UndefinedCalls.Using.expand_stdlib(name, opts, timeout)
      end

      source = "defmodule Proj.MTest do
  use ExUnit.Case
  test \"t\" do
    gone()
  end
end
"
      report = UndefinedCalls.check_sources([{"test/m_test.exs", source}], expand_stdlib: failing)

      assert report.findings == []

      assert [%{reason: "use_expansion_failed", count: 1, sample: ["Proj.MTest"]}] =
               report.skipped

      assert report.modules_skipped == 1
      assert Enum.any?(report.notes, &(&1 =~ "incomplete"))

      reasons = Enum.map(report.unverified, & &1.reason)
      assert "use_expansion_failed ExUnit.Case (timed out after 5000 ms)" in reasons
      assert report.calls_unverified == 2
    end
  end

  describe "generated definitions" do
    test "record accessors, exception and struct functions resolve" do
      report =
        check([
          {"lib/r.ex",
           """
           defmodule Proj.R do
             require Record
             Record.defrecordp(:state, a: 1)
             def get(s), do: {state(s), state(s, :a), state()}
           end
           """},
          {"lib/e.ex", "defmodule Proj.E do\n  defexception [:message]\nend\n"},
          {"lib/m.ex",
           """
           defmodule Proj.M do
             def r, do: {Proj.E.exception([]), Proj.E.message(nil), Proj.E.__struct__()}
           end
           """}
        ])

      assert report.findings == []
      assert report.calls_unverified == 0
    end

    test "protocol functions resolve" do
      report =
        check([
          {"lib/p.ex", "defprotocol Proj.P do\n  def go(x)\nend\n"},
          {"lib/m.ex",
           "defmodule Proj.M do\n  def r(x), do: {Proj.P.go(x), Proj.P.impl_for(x)}\nend\n"}
        ])

      assert report.findings == []
    end
  end

  describe "nested modules" do
    test "a nested module is aliased in its parent and inherits imports, not functions" do
      report =
        check([
          {"lib/util.ex", @util},
          {"lib/o.ex",
           """
           defmodule Proj.Outer do
             import Proj.Util

             defmodule Inner do
               def f, do: a(1)
               def g, do: outer_only()
             end

             def h, do: Inner.f()
             defp outer_only, do: :ok
           end
           """}
        ])

      assert calls(report) == ["outer_only/0"]
    end
  end

  describe "adversarial input" do
    test "no files gives an empty, clean report" do
      assert %{calls_checked: 0, findings: [], unverified: [], modules_skipped: 0} = check([])
    end

    test "a file that does not parse is skipped with its reason" do
      report = check([{"lib/broken.ex", "defmodule X do\n  def f(\n"}])

      assert report.modules_skipped == 1
      assert [%{reason: "parse_error", count: 1, sample: ["lib/broken.ex"]}] = report.skipped
    end

    test "top-level code outside any module is checked against Kernel only" do
      report = check([{"test/test_helper.exs", "ExUnit.start()\nconfigure_things()\n"}])
      assert calls(report) == ["configure_things/0"]
    end
  end
end
