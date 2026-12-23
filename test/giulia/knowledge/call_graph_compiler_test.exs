defmodule Giulia.Knowledge.CallGraphCompilerTest do
  # Compares the builder's function-level call edges with the calls in the
  # compiled code, read by `:xref` from the .beam files. A call the source
  # makes and the graph misses, or an edge the graph has and the code does
  # not make, fails here instead of being found by hand.
  #
  # Rules, applied to both sides:
  #   - only function-level edges; Pass 3's module-level {:calls, :xref}
  #     comes from the compiler too and would make the check circular
  #   - self-edges are dropped: the builder omits recursion on purpose
  #   - `MACRO-name/N+1` in a .beam is the macro name/N. The builder does not
  #     walk defmacro bodies (caller is a macro) and a macro call disappears
  #     on expansion (callee is a macro): such pairs are counted, not compared
  #   - functions the compiler generates are excluded by the exact names in
  #     @generated_functions
  #   - Phoenix compiles a component declared with `attr` as
  #     "name (overridable N)/A": that is the function name/A of the source
  #   - xref writes a call whose module or function is a runtime value as
  #     `$M_EXPR` / `$F_EXPR`: no static graph can name its callee, so such
  #     pairs are counted, not compared
  #   - Plug.Router compiles route bodies into `do_match/4`; in the graph their
  #     caller is the router module, labelled :route_body
  #   - a compiler pair whose caller or callee has no graph vertex is listed
  #     separately: a missing vertex is a bug of its own
  #
  # Differences that are right are listed as exact pairs with a reason. An
  # entry that no longer matches a difference fails the test.
  use ExUnit.Case, async: false

  alias Giulia.AST.Processor
  alias Giulia.Knowledge.Builder

  # Excluded by default (test_helper.exs) until every difference is fixed or
  # listed; run with `--include call_graph_compiler`.
  @moduletag :call_graph_compiler
  @moduletag timeout: 600_000

  @fixture_dir Path.expand("../../fixtures/call_graph", __DIR__)

  @generated_functions MapSet.new([
                         "__info__/1",
                         "module_info/0",
                         "module_info/1",
                         "__struct__/0",
                         "__struct__/1",
                         "__impl__/1",
                         "__protocol__/1",
                         "impl_for/1",
                         "impl_for!/1",
                         "behaviour_info/1"
                       ])

  # {:compiler_only | :giulia_only, caller, callee, reason}
  @fixture_exceptions []
  @lib_exceptions []

  @tag :tmp_dir
  test "corpus B: the fixtures' call edges match the compiled fixtures", %{tmp_dir: dir} do
    files = Path.wildcard(Path.join(@fixture_dir, "*.ex"))

    # xref reads calls from debug info, which this VM's compiler options leave out.
    debug_info = Code.get_compiler_option(:debug_info)
    Code.put_compiler_option(:debug_info, true)

    try do
      {:ok, _modules, _diagnostics} =
        Kernel.ParallelCompiler.compile_to_path(files, dir, return_diagnostics: true)
    after
      Code.put_compiler_option(:debug_info, debug_info)
    end

    files
    |> analyze()
    |> compare(dir)
    |> assert_matches("corpus B (#{@fixture_dir})", @fixture_exceptions)
  end

  test "corpus A: Giulia's lib/ call edges match its compiled .beam files" do
    files = Path.wildcard(Path.join(File.cwd!(), "lib/**/*.ex"))
    ebin = Application.app_dir(:giulia, "ebin")

    files
    |> analyze()
    |> compare(ebin)
    |> assert_matches("corpus A (lib/, #{ebin})", @lib_exceptions)
  end

  defp analyze(files) do
    for path <- files, into: %{} do
      {:ok, data} = Processor.analyze_file(path)
      {path, data}
    end
  end

  defp compare(ast_data, ebin) do
    graph = Builder.build_graph(ast_data)
    modules = for {_p, d} <- ast_data, m <- d[:modules] || [], into: MapSet.new(), do: m.name
    macros = macro_vertices(ast_data)
    {giulia, giulia_labels, giulia_dropped} = giulia_edges(graph, macros)
    {compiler, compiler_dropped, no_vertex} = compiler_edges(ebin, modules, graph)

    %{
      giulia: giulia,
      giulia_labels: giulia_labels,
      compiler: compiler,
      dropped: Map.merge(giulia_dropped, compiler_dropped),
      no_vertex: no_vertex,
      compiler_only: MapSet.difference(compiler, giulia),
      giulia_only: MapSet.difference(giulia, compiler)
    }
  end

  defp macro_vertices(ast_data) do
    for {_p, d} <- ast_data,
        f <- d[:functions] || [],
        f[:type] in [:defmacro, :defmacrop],
        into: MapSet.new(),
        do: "#{f[:module]}.#{f.name}/#{f.arity}"
  end

  defp giulia_edges(graph, macros) do
    calls =
      for %{v1: from, v2: to, label: {:calls, via}} <- Graph.edges(graph),
          via != :xref,
          from != to,
          function_vertex?(graph, from) or via == :route_body,
          function_vertex?(graph, to),
          do: {{from, to}, via}

    {into_macro, compared} = Enum.split_with(calls, fn {{_, to}, _} -> to in macros end)
    labels = Enum.group_by(compared, &elem(&1, 0), &elem(&1, 1))

    {MapSet.new(Map.keys(labels)), labels, %{giulia_edge_into_macro: length(into_macro)}}
  end

  defp function_vertex?(graph, vertex), do: :function in Graph.vertex_labels(graph, vertex)

  # A compiler caller is a function, or the module `caller/2` puts in its place.
  defp caller_vertex?(graph, vertex),
    do: function_vertex?(graph, vertex) or :module in Graph.vertex_labels(graph, vertex)

  defp compiler_edges(ebin, modules, graph) do
    {set, dropped, no_vertex} =
      ebin
      |> project_calls(modules)
      |> Enum.reduce({MapSet.new(), %{}, []}, &sort_pair(&1, &2, graph))

    {set, dropped, no_vertex |> Enum.uniq() |> Enum.sort()}
  end

  defp project_calls(ebin, modules) do
    for {from, to} <- xref_calls(ebin),
        {:ok, from_mod, from_fun} <- [split_mfa(from)],
        {:ok, to_mod, to_fun} <- [split_mfa(to)],
        from_mod in modules and (to_mod in modules or dynamic?(to_mod)),
        do: {caller(from_mod, from_fun), "#{to_mod}.#{to_fun}", {to_mod, from_fun, to_fun}}
  end

  defp caller(router, "do_match/4"), do: router
  defp caller(module, fun), do: "#{module}.#{fun}"

  defp sort_pair({from, to, names}, {set, dropped, no_vertex}, graph) do
    case classify(from, to, names, graph) do
      :compare -> {MapSet.put(set, {from, to}), dropped, no_vertex}
      {:no_vertex, side} -> {set, dropped, [{side, from, to} | no_vertex]}
      reason -> {set, Map.update(dropped, reason, 1, &(&1 + 1)), no_vertex}
    end
  end

  defp classify(from, to, _names, _graph) when from == to, do: :self_edge

  defp classify(from, to, names, graph) do
    case name_rule(names) do
      nil -> vertex_check(caller_vertex?(graph, from), function_vertex?(graph, to))
      reason -> reason
    end
  end

  defp name_rule({to_mod, from_fun, to_fun}) do
    cond do
      dynamic_call?(to_mod, to_fun) -> :dynamic_call
      String.starts_with?(from_fun, "MACRO-") -> :compiler_caller_is_macro
      String.starts_with?(to_fun, "MACRO-") -> :compiler_callee_is_macro
      generated?(from_fun, to_fun) -> :generated
      true -> nil
    end
  end

  defp dynamic_call?(to_mod, to_fun),
    do: dynamic?(to_mod) or String.starts_with?(to_fun, "$F_EXPR/")

  defp generated?(from_fun, to_fun),
    do: from_fun in @generated_functions or to_fun in @generated_functions

  defp vertex_check(true, true), do: :compare
  defp vertex_check(false, true), do: {:no_vertex, :caller}
  defp vertex_check(true, false), do: {:no_vertex, :callee}
  defp vertex_check(false, false), do: {:no_vertex, :both}

  defp xref_calls(ebin) do
    {:ok, xref} = :xref.start(xref_mode: :functions)

    try do
      :xref.set_default(xref, warnings: false, verbose: false)
      {:ok, [_ | _]} = :xref.add_directory(xref, String.to_charlist(ebin))
      # E = LC + XC: every local and external call between functions.
      {:ok, calls} = :xref.q(xref, ~c"E")
      calls
    after
      :xref.stop(xref)
    end
  end

  defp split_mfa({mod, fun, arity}) when is_atom(mod) and is_atom(fun) and is_integer(arity) do
    name = String.replace(Atom.to_string(fun), ~r/ \(overridable \d+\)$/, "")
    {:ok, inspect(mod), "#{name}/#{arity}"}
  end

  defp split_mfa(_other), do: :skip

  defp dynamic?(module), do: module == inspect(:"$M_EXPR")

  defp assert_matches(report, corpus, exceptions) do
    assert MapSet.size(report.giulia) > 0, "#{corpus}: the graph has no call edges"
    assert MapSet.size(report.compiler) > 0, "#{corpus}: xref found no calls"

    expected = MapSet.new(exceptions, fn {side, from, to, _reason} -> {side, from, to} end)

    actual =
      MapSet.union(
        MapSet.new(report.compiler_only, fn {f, t} -> {:compiler_only, f, t} end),
        MapSet.new(report.giulia_only, fn {f, t} -> {:giulia_only, f, t} end)
      )

    unexplained = MapSet.difference(actual, expected)
    stale = MapSet.difference(expected, actual)

    if MapSet.size(unexplained) > 0 or MapSet.size(stale) > 0 or report.no_vertex != [] do
      flunk(render(report, corpus, unexplained, stale))
    end
  end

  defp render(report, corpus, unexplained, stale) do
    lines =
      for {side, from, to} <- Enum.sort(unexplained) do
        labels = Map.get(report.giulia_labels, {from, to}, [])
        "  #{side} #{from} -> #{to}#{if labels != [], do: " #{inspect(labels)}", else: ""}"
      end

    no_vertex = for {side, f, t} <- report.no_vertex, do: "  #{side} missing: #{f} -> #{t}"
    only = MapSet.size(report.compiler_only)

    """
    #{corpus}
      compared: compiler #{MapSet.size(report.compiler)}, giulia #{MapSet.size(report.giulia)}
      compiler_only #{only}, giulia_only #{MapSet.size(report.giulia_only)}, no_vertex #{length(no_vertex)}
      not compared: #{inspect(report.dropped)}
    stale exceptions (#{MapSet.size(stale)}): #{inspect(Enum.sort(stale))}
    unexplained differences (#{length(lines)}):
    #{Enum.join(lines, "\n")}
    endpoints without a graph vertex (#{length(no_vertex)}):
    #{Enum.join(no_vertex, "\n")}
    """
  end
end
