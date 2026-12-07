defmodule Giulia.Knowledge.UndefinedCalls do
  @moduledoc """
  Undefined-call detection: calls whose target function does not exist.

  Every call into the project is classified:

    * **resolved** — a definition with that name and arity is in scope;
    * **undefined** — no definition matches and nothing in scope could
      define one: a finding, with the reason (`no function named f`,
      `f defined with arity 1, called with 2`, `M.f/1 is private`);
    * **unverified** — no definition matches, but something in scope can
      define functions that source analysis does not enumerate (a `use`,
      an import of a module outside the project without a literal `only:`,
      `@before_compile`, a definition with a computed name). Every such
      cause is recorded.

  Calls into modules outside the project (stdlib, dependencies) are out of
  scope and not counted.

  Unverified calls are grouped by cause, each with `calls` (calls the
  cause could explain) and `only_cause` (calls nothing else could
  explain). A call with several causes counts in each of its groups, so
  the group counts can add up to more than `calls_unverified`.

  This module currently implements the source route: names are resolved
  from the AST, with `Kernel` and `Kernel.SpecialForms` imported
  implicitly. Their export lists come from the daemon's own Elixir
  version, which may differ from the analysed project's.
  """

  alias Giulia.AST.LexicalScope
  alias Giulia.Knowledge.UndefinedCalls.Scope
  alias Giulia.Knowledge.UndefinedCalls.Walker

  @kernel (Kernel.__info__(:functions) ++ Kernel.__info__(:macros)) |> MapSet.new()

  @type finding :: %{
          path: String.t(),
          line: non_neg_integer(),
          call: String.t(),
          reason: String.t(),
          text: String.t(),
          route: String.t()
        }

  @type report :: %{
          calls_checked: non_neg_integer(),
          calls_unverified: non_neg_integer(),
          findings: [finding()],
          unverified: [map()],
          modules_skipped: non_neg_integer(),
          skipped: [map()],
          notes: [String.t()]
        }

  @doc """
  Check a set of source files, given as `{path, source}`. Every file is
  parsed in its own task, so no process holds all the trees at once.
  """
  @spec check_sources([{String.t(), String.t()}], keyword()) :: report()
  def check_sources(sources, opts \\ []) do
    concurrency = Keyword.get(opts, :max_concurrency, System.schedulers_online())

    results =
      sources
      |> Task.async_stream(&analyze_file/1,
        max_concurrency: concurrency,
        timeout: Keyword.get(opts, :timeout, 60_000),
        on_timeout: :kill_task,
        zip_input_on_exit: true
      )
      |> Enum.map(fn
        {:ok, result} ->
          result

        {:exit, {{path, _source}, reason}} ->
          {:error, path, "analysis failed: #{inspect(reason)}"}
      end)

    {files, failures} = Enum.split_with(results, &match?({:ok, _}, &1))
    files = Enum.map(files, fn {:ok, file} -> file end)

    project = Enum.reduce(files, %{}, fn file, acc -> Scope.merge(acc, file.definitions) end)

    files
    |> Enum.flat_map(fn file -> Enum.map(file.calls, &{file, &1}) end)
    |> Enum.map(fn {file, call} -> {file, call, classify(call, file, project)} end)
    |> Enum.reject(fn {_file, _call, verdict} -> verdict == :out_of_scope end)
    |> build_report(failures)
  end

  defp analyze_file({path, source}) do
    case Sourceror.parse_string(source) do
      {:ok, ast} ->
        walked = Walker.walk(ast)
        lines = source |> String.split(["\r\n", "\n"]) |> List.to_tuple()

        {:ok,
         %{
           path: path,
           calls: walked.calls,
           scopes: walked.scopes,
           definitions: Scope.definitions(ast, walked.modules),
           text: Map.new(walked.calls, &{&1.line, line_text(lines, &1.line)})
         }}

      {:error, _} ->
        {:error, path, "parse_error"}
    end
  end

  defp line_text(lines, line) when line > 0 and line <= tuple_size(lines),
    do: String.trim(elem(lines, line - 1))

  defp line_text(_lines, _line), do: ""

  # ----------------------------------------------------------------------------
  # Classification
  # ----------------------------------------------------------------------------

  defp classify(%{kind: :remote, target: target} = call, _file, project) do
    case Map.fetch(project, target) do
      {:ok, entry} -> remote_verdict(entry, call)
      :error -> :out_of_scope
    end
  end

  defp classify(%{kind: :local} = call, file, project) do
    scope = Map.fetch!(file.scopes, call.scope)
    entry = Map.get(project, call.module, %{defs: %{}, gaps: []})
    signature = {call.name, call.arity}

    cond do
      kernel_admits?(scope.imports, call.name, call.arity) -> :resolved
      Map.has_key?(entry.defs, signature) -> :resolved
      true -> local_unresolved(call, scope, entry, project)
    end
  end

  defp remote_verdict(entry, call) do
    case Map.get(entry.defs, {call.name, call.arity}) do
      :public ->
        :resolved

      :private ->
        {:undefined, "#{call_label(call)} is private"}

      nil when entry.gaps != [] ->
        {:unverified, entry.gaps}

      nil ->
        {:undefined, missing_reason(call, entry.defs)}
    end
  end

  defp local_unresolved(call, scope, entry, project) do
    imported =
      Enum.filter(scope.imports, fn spec ->
        spec.module != "Kernel" and LexicalScope.import_admits?(spec, call.name, call.arity)
      end)

    if Enum.any?(imported, &import_resolves?(&1, call, project)) do
      :resolved
    else
      causes =
        Enum.flat_map(imported, &import_causes(&1, project)) ++
          Enum.map(scope.uses, &%{cause: "use", subject: &1}) ++
          Enum.reject(entry.gaps, &(&1.cause == "use"))

      case Enum.uniq(causes) do
        [] ->
          defs =
            Enum.reduce(imported, entry.defs, fn spec, acc ->
              Map.merge(acc, project |> Map.get(spec.module, %{defs: %{}}) |> Map.fetch!(:defs))
            end)

          {:undefined, missing_reason(call, defs)}

        causes ->
          {:unverified, causes}
      end
    end
  end

  defp import_resolves?(spec, call, project) do
    case Map.fetch(project, spec.module) do
      {:ok, entry} -> Map.get(entry.defs, {call.name, call.arity}) == :public
      # The compiler rejects a literal `only:` naming a function that does not exist.
      :error -> is_list(spec.only)
    end
  end

  defp import_causes(spec, project) do
    case Map.fetch(project, spec.module) do
      {:ok, entry} -> entry.gaps
      :error -> [%{cause: "import", subject: spec.module}]
    end
  end

  defp kernel_admits?(imports, name, arity) do
    MapSet.member?(@kernel, {name, arity}) and
      case Enum.find(imports, &(&1.module == "Kernel")) do
        nil -> true
        spec -> LexicalScope.import_admits?(spec, name, arity)
      end
  end

  defp missing_reason(call, defs) do
    arities = for {{name, arity}, _} <- defs, name == call.name, do: arity

    case Enum.sort(arities) do
      [] ->
        "no function named #{call.name}"

      list ->
        "#{call.name} defined with arity #{Enum.join(list, ", ")}, called with #{call.arity}"
    end
  end

  defp call_label(%{kind: :remote, target: target, name: name, arity: arity}),
    do: "#{target}.#{name}/#{arity}"

  defp call_label(%{name: name, arity: arity}), do: "#{name}/#{arity}"

  # ----------------------------------------------------------------------------
  # Report
  # ----------------------------------------------------------------------------

  defp build_report(classified, failures) do
    findings =
      for {file, call, {:undefined, reason}} <- classified do
        %{
          path: file.path,
          line: call.line,
          call: call_label(call),
          reason: reason,
          text: Map.get(file.text, call.line, ""),
          route: "source"
        }
      end

    unverified = for {file, call, {:unverified, causes}} <- classified, do: {file, call, causes}

    %{
      calls_checked: length(classified),
      calls_unverified: length(unverified),
      findings: Enum.sort_by(findings, &{&1.path, &1.line}),
      unverified: group_unverified(unverified),
      modules_skipped: length(failures),
      skipped: group_skipped(failures),
      notes: notes(findings, unverified)
    }
  end

  defp group_unverified(unverified) do
    unverified
    |> Enum.flat_map(fn {file, call, causes} ->
      Enum.map(causes, &{cause_label(&1), file, call, length(causes) == 1})
    end)
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.map(fn {reason, entries} ->
      {_reason, file, call, _only} = hd(entries)

      %{
        reason: reason,
        calls: length(entries),
        only_cause: Enum.count(entries, &elem(&1, 3)),
        example: %{
          path: file.path,
          line: call.line,
          call: call_label(call),
          text: Map.get(file.text, call.line, "")
        }
      }
    end)
    |> Enum.sort_by(&{-&1.calls, &1.reason})
  end

  defp cause_label(%{cause: cause, subject: subject}), do: "#{cause} #{subject}"

  defp group_skipped([]), do: []

  defp group_skipped(failures) do
    failures
    |> Enum.group_by(fn {:error, _path, reason} -> reason end, fn {:error, path, _} -> path end)
    |> Enum.map(fn {reason, paths} ->
      %{reason: reason, count: length(paths), sample: Enum.take(Enum.sort(paths), 5)}
    end)
  end

  defp notes(findings, unverified) do
    overlap =
      "A call with several causes counts in each of its unverified groups; " <>
        "group counts can add up to more than calls_unverified."

    not_clean =
      if findings == [] and unverified != [] do
        [
          "No undefined calls were found, but #{length(unverified)} calls could not be " <>
            "verified: the result is not clean."
        ]
      else
        []
      end

    [overlap | not_clean]
  end
end
