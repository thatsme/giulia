defmodule Giulia.Knowledge.UndefinedCalls.Compiled do
  @moduledoc """
  Undefined calls from compiled code: `:xref` in `:functions` mode over a
  project's `.beam` files.

  Compiled code has `use`, `import`, records and computed definitions
  already expanded, and the compiler has rejected undefined local and
  imported calls. What remains to check is remote calls, and xref settles
  those exactly: every call whose callee is not defined. Only callees in
  the project's own modules (those with a `.beam` in the analysed
  directory) are reported — calls into Elixir, OTP and dependencies are
  out of scope, so no library path is needed.

  Each module's source file comes from its `compile_info` chunk; the
  reason for a finding from the callee's `exports` and `locals` chunks.
  `.beam` files are read with `:beam_lib`; project modules are never
  loaded into the daemon. Only modules xref could analyse (compiled with
  debug information) are covered. A module whose source file is newer than its
  `.beam`, or no longer exists, is stale: it is left out, so its file is
  checked from source instead.

  Mix decides what to recompile by content, not by modification time: a
  source file touched without being changed (a checkout, a copy) keeps its
  older `.beam`. Such a file is not stale when the project's last
  successful compile *started* after the file was last modified, since that
  compile compared its content and found nothing to rebuild.
  """

  @undefined_calls_with_lines ~c"(XLin) ((XC - UC) || (XU - X - B))"

  @type finding :: %{
          path: String.t(),
          line: non_neg_integer(),
          name: atom(),
          arity: non_neg_integer(),
          call: String.t(),
          caller: String.t(),
          reason: String.t()
        }

  @type result :: %{
          sources: MapSet.t(String.t()),
          modules: non_neg_integer(),
          findings: [finding()]
        }

  @doc """
  Analyse every `.beam` in `ebin_dir`. `sources` are the source files
  whose modules are all compiled and fresh; `findings` the undefined calls
  made from them into project modules. `compiled_since` is the start of
  the last successful compile into `ebin_dir`, in POSIX seconds, or `nil`
  when none is known: a source not modified since then is fresh whatever
  its `.beam`'s modification time.
  """
  @spec check(String.t(), integer() | nil) :: {:ok, result()} | {:error, String.t()}
  def check(ebin_dir, compiled_since \\ nil) do
    case Path.wildcard(Path.join(ebin_dir, "*.beam")) do
      [] -> {:error, "no .beam files in #{ebin_dir}"}
      beams -> run_xref(ebin_dir, beams, compiled_since)
    end
  end

  defp run_xref(ebin_dir, beams, compiled_since) do
    {:ok, xref} = :xref.start(xref_mode: :functions)

    try do
      :xref.set_default(xref, warnings: false, verbose: false)

      with {:ok, modules} <- :xref.add_directory(xref, String.to_charlist(ebin_dir)),
           :ok <- analysed(modules, ebin_dir),
           {:ok, calls} <- :xref.q(xref, @undefined_calls_with_lines) do
        {:ok, build(Map.take(beam_info(beams, compiled_since), modules), calls)}
      else
        {:error, kind, reason} -> {:error, "xref #{inspect(kind)}: #{inspect(reason)}"}
        {:error, reason} -> {:error, reason}
      end
    after
      :xref.stop(xref)
    end
  end

  # xref skips a .beam without debug information: such modules are not
  # covered, and with none at all the compiled route has nothing to say.
  defp analysed([], ebin_dir),
    do:
      {:error, "no .beam in #{ebin_dir} has debug information (compiled with debug_info: false)"}

  defp analysed(_modules, _ebin_dir), do: :ok

  # module => %{source, fresh?, exports, locals}
  defp beam_info(beams, compiled_since) do
    Map.new(beams, fn beam ->
      {:ok, {module, chunks}} =
        :beam_lib.chunks(String.to_charlist(beam), [:compile_info, :exports, :locals])

      source =
        chunks |> Keyword.fetch!(:compile_info) |> Keyword.get(:source, ~c"") |> List.to_string()

      {module,
       %{
         source: source,
         fresh?: fresh?(source, beam, compiled_since),
         exports: Keyword.fetch!(chunks, :exports),
         locals: Keyword.fetch!(chunks, :locals)
       }}
    end)
  end

  # Strictly before the compile started: a file modified in the same
  # second may have changed after Mix read it.
  defp fresh?(source, beam, compiled_since) do
    with {:ok, %{mtime: source_mtime}} <- File.stat(source, time: :posix),
         {:ok, %{mtime: beam_mtime}} <- File.stat(beam, time: :posix) do
      source_mtime <= beam_mtime or
        (is_integer(compiled_since) and source_mtime < compiled_since)
    else
      _ -> false
    end
  end

  defp build(info, calls) do
    stale_sources = for {_m, %{fresh?: false, source: s}} <- info, into: MapSet.new(), do: s

    sources =
      for {_m, %{fresh?: true, source: s}} <- info,
          s not in stale_sources,
          into: MapSet.new(),
          do: s

    findings =
      for {{{caller_m, caller_f, caller_a}, {callee_m, name, arity}}, lines} <- calls,
          %{source: source} <- [Map.get(info, caller_m)],
          MapSet.member?(sources, source),
          %{} = callee <- [Map.get(info, callee_m)],
          line <- lines do
        %{
          path: source,
          line: line,
          name: name,
          arity: arity,
          call: "#{module_name(callee_m)}.#{name}/#{arity}",
          caller: "#{module_name(caller_m)}.#{caller_f}/#{caller_a}",
          reason: reason(callee_m, name, arity, callee)
        }
      end

    %{
      sources: sources,
      modules: map_size(info),
      findings: Enum.sort_by(findings, &{&1.path, &1.line})
    }
  end

  defp reason(module, name, arity, %{exports: exports, locals: locals}) do
    arities = for {^name, a} <- exports, do: a

    cond do
      {name, arity} in locals ->
        "#{module_name(module)}.#{name}/#{arity} is private"

      arities != [] ->
        "#{name} defined with arity #{arities |> Enum.sort() |> Enum.join(", ")}, called with #{arity}"

      true ->
        "no function named #{name}"
    end
  end

  defp module_name(module), do: module |> Atom.to_string() |> String.replace_prefix("Elixir.", "")
end
