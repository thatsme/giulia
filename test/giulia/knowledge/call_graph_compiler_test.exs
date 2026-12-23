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
  #   - Plug.Router compiles route bodies into `do_match/4` and `to: Mod` into
  #     `plug_router_to_N/2`, and Plug.Builder
  #     compiles `plug :name` and `plug Mod` into `plug_builder_call/2`; in the
  #     graph the caller of all is the module, labelled :route_body,
  #     :function_plug or :module_plug
  #   - a function that a library's macro generated (`use Plug.Router` makes
  #     match/2) is not in the source and has no graph vertex. The .beam names
  #     the macro's module in each definition's `context`. A pair is counted,
  #     not compared, when its callee and any end without a vertex came from a
  #     library that way
  #   - a function that a project's `__using__` generated has no vertex either.
  #     Its caller in the graph is the module that uses it, labelled
  #     :injected_def
  #   - any other pair with an end that has no graph vertex is a difference:
  #     the graph misses a function, or the caller of one
  #
  # Differences that are right, and known gaps of the graph, are listed as
  # exact pairs with a reason. An entry that no longer matches a difference
  # fails the test.
  use ExUnit.Case, async: false

  alias Giulia.AST.Processor
  alias Giulia.Knowledge.Builder

  @moduletag timeout: 600_000

  # Labels of the calls whose caller in the graph is a module.
  @module_callers [:route_body, :function_plug, :module_plug, :injected_def]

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

  @forward "`forward` hands the plug to Plug.forward/4 as a value: no call in the .beam"
  @plug_init "Plug.Builder runs init/1 at compile time: the .beam holds its result"
  @mfa_tuple "the MFA tuple of a child spec: a reference, not a call in the code"

  # {:compiler_only | :giulia_only | :no_vertex, caller, callee, reason}
  @fixture_exceptions [
    {:giulia_only, "CG.Pipeline", "CG.ModulePlug.init/1", @plug_init},
    {:giulia_only, "CG.Routes", "CG.RoutePlug.init/1", @plug_init},
    {:giulia_only, "CG.Routes", "CG.ForwardPlug.init/1", @plug_init},
    {:giulia_only, "CG.Routes", "CG.ForwardPlug.call/2", @forward}
  ]
  @lib_exceptions [
    {:giulia_only, "Giulia.Intelligence.EmbeddingServing.child_spec/1",
     "Giulia.Intelligence.EmbeddingServing.start_link/1", @mfa_tuple},
    {:giulia_only, "Giulia.Daemon.Endpoint", "Giulia.Daemon.Plugs.McpForward.init/1", @plug_init},
    {:giulia_only, "Giulia.Daemon.Endpoint", "Giulia.Daemon.Plugs.McpForward.call/2", @forward}
  ]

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
          function_vertex?(graph, from) or via in @module_callers,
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
    from_library = library_functions(ebin, modules)

    injected = injected_functions(ebin, modules, graph)

    ebin
    |> project_calls(modules, injected)
    |> Enum.reduce({MapSet.new(), %{}, MapSet.new()}, &sort_pair(&1, &2, graph, from_library))
  end

  # The functions that only a library's macros defined, as `{module, name,
  # arity}`. A clause can carry the context when the definition does not.
  defp library_functions(ebin, modules) do
    for {mfa, contexts} <- macro_functions(ebin),
        Enum.all?(contexts, &(inspect(&1) not in modules)),
        into: MapSet.new(),
        do: mfa
  end

  # The functions a project's macro defined and the source does not, as
  # "Mod.fun/N".
  defp injected_functions(ebin, modules, graph) do
    for {{module, name, arity}, contexts} <- macro_functions(ebin),
        Enum.any?(contexts, &(inspect(&1) in modules)),
        vertex = "#{inspect(module)}.#{name}/#{arity}",
        not function_vertex?(graph, vertex),
        into: MapSet.new(),
        do: vertex
  end

  # `{{module, name, arity}, contexts}` of the definitions a macro made.
  defp macro_functions(ebin) do
    for beam <- Path.wildcard(Path.join(ebin, "*.beam")),
        {:ok, {module, [debug_info: {:debug_info_v1, _, {:elixir_v1, info, _}}]}} <-
          [:beam_lib.chunks(String.to_charlist(beam), [:debug_info])],
        {{name, arity}, _kind, meta, clauses} <- info.definitions,
        contexts = for(m <- [meta | Enum.map(clauses, &elem(&1, 0))], c = m[:context], do: c),
        contexts != [],
        do: {{module, name, arity}, contexts}
  end

  defp project_calls(ebin, modules, injected) do
    for {from, to} <- xref_calls(ebin),
        {:ok, from_mod, from_fun} <- [split_mfa(from)],
        {:ok, to_mod, to_fun} <- [split_mfa(to)],
        from_mod in modules and (to_mod in modules or dynamic?(to_mod)),
        do:
          {caller(from_mod, from_fun, injected), "#{to_mod}.#{to_fun}",
           {to_mod, from_fun, to_fun}, {from, to}}
  end

  defp caller(module, generated, _injected)
       when generated in ["do_match/4", "plug_builder_call/2"],
       do: module

  defp caller(module, "plug_router_to_" <> _, _injected), do: module

  defp caller(module, fun, injected) do
    vertex = "#{module}.#{fun}"
    if vertex in injected, do: module, else: vertex
  end

  defp sort_pair({from, to, names, mfas}, {set, dropped, no_vertex}, graph, from_library) do
    case classify(from, to, names, graph) do
      :compare ->
        {MapSet.put(set, {from, to}), dropped, no_vertex}

      {:no_vertex, side} ->
        if library_pair?(side, mfas, from_library),
          do: {set, count(dropped, :library_function), no_vertex},
          else: {set, dropped, MapSet.put(no_vertex, {from, to})}

      reason ->
        {set, count(dropped, reason), no_vertex}
    end
  end

  defp count(dropped, reason), do: Map.update(dropped, reason, 1, &(&1 + 1))

  # Generated code that calls a function of the source is not explained by its
  # caller being generated: that function is called, and the graph misses it.
  defp library_pair?(:caller, _mfas, _from_library), do: false
  defp library_pair?(:callee, {_from, to}, from_library), do: to in from_library

  defp library_pair?(:both, {from, to}, from_library),
    do: from in from_library and to in from_library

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
      for side <- [:compiler_only, :giulia_only, :no_vertex],
          {from, to} <- Map.fetch!(report, side),
          into: MapSet.new(),
          do: {side, from, to}

    unexplained = MapSet.difference(actual, expected)
    stale = MapSet.difference(expected, actual)

    if MapSet.size(unexplained) > 0 or MapSet.size(stale) > 0,
      do: flunk(render(report, corpus, unexplained, stale))
  end

  defp render(report, corpus, unexplained, stale) do
    lines =
      for {side, from, to} <- Enum.sort(unexplained) do
        labels = Map.get(report.giulia_labels, {from, to}, [])
        "  #{side} #{from} -> #{to}#{if labels != [], do: " #{inspect(labels)}", else: ""}"
      end

    only = MapSet.size(report.compiler_only)

    """
    #{corpus}
      compared: compiler #{MapSet.size(report.compiler)}, giulia #{MapSet.size(report.giulia)}
      compiler_only #{only}, giulia_only #{MapSet.size(report.giulia_only)}, no_vertex #{MapSet.size(report.no_vertex)}
      not compared: #{inspect(report.dropped)}
    stale exceptions (#{MapSet.size(stale)}): #{inspect(Enum.sort(stale))}
    unexplained differences (#{length(lines)}):
    #{Enum.join(lines, "\n")}
    """
  end
end
