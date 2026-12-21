defmodule Giulia.Enrichment.Sources.Credo do
  @moduledoc """
  Parses `mix credo --format json` output into normalized
  `Giulia.Enrichment.Source.finding/0` entries.

  Pre-flight against Plausible (466 files, 3867 functions): 98 issues
  in 39KB JSON, ~10% module-only scopes, 100% field coverage. Parser
  shape and severity mapping are validated against that data.

  A finding's `filename` and `line_no` are resolved to the function that
  covers the line with `Giulia.Enrichment.FunctionIndex`, the index the
  location-based sources share; Credo's `scope` names the function when
  no function covers the line.
  """

  @behaviour Giulia.Enrichment.Source

  alias Giulia.Enrichment.{FunctionIndex, Registry}

  # Severity mapping lives in `priv/config/enrichment_sources.json`
  # under `severity_map` for the `credo` source. The Credo "warning"
  # category — misleadingly named, these are real bugs (IEx.pry left
  # in code, String.to_atom/1 on user input, RaiseInsideRescue) —
  # is mapped to `:error` there. Tunable without recompile.

  @impl true
  def tool_name, do: :credo

  @impl true
  def target_granularity, do: :function

  @impl true
  def parse(payload_path, project_path)
      when is_binary(payload_path) and is_binary(project_path) do
    with {:ok, content} <- File.read(payload_path),
         {:ok, %{"issues" => issues}} when is_list(issues) <- Jason.decode(content) do
      index = FunctionIndex.build(project_path)
      {:ok, Enum.map(issues, &issue_to_finding(&1, index))}
    else
      {:error, reason} -> {:error, {:read_or_decode_failed, reason}}
      {:ok, other} -> {:error, {:unexpected_shape, other}}
    end
  end

  # ============================================================================
  # Per-issue mapping
  # ============================================================================

  defp issue_to_finding(issue, index) do
    severity = Registry.severity_for(:credo, issue["category"])
    base = base_finding(issue, severity)

    case parse_scope(issue["scope"]) do
      {:function_scope, module, function} ->
        resolve_function(base, module, function, issue, index)

      {:module_scope, module} ->
        Map.merge(base, %{scope: :module, module: module})

      :unparseable ->
        # No scope: keep the file/line and attach to the file's module
        # (a name derived from the file name when it is not indexed).
        Map.merge(base, %{
          scope: :module,
          module: FunctionIndex.module_of(index, issue["filename"])
        })
    end
  end

  defp base_finding(issue, severity) do
    %{
      severity: severity,
      check: issue["check"] || "",
      message: issue["message"] || "",
      file: issue["filename"],
      line: issue["line_no"],
      column: issue["column"],
      column_end: issue["column_end"]
    }
    |> drop_nil_keys([:file, :line, :column, :column_end])
  end

  # ============================================================================
  # Scope parsing
  # ============================================================================
  #
  # Credo's scope is "Module.Submodule.function_name" (function form) or
  # "Module.Submodule" (module form). The function form's last segment
  # starts with a lowercase letter (or _); module segments capitalize.

  defp parse_scope(nil), do: :unparseable
  defp parse_scope(""), do: :unparseable

  defp parse_scope(scope) when is_binary(scope) do
    parts = String.split(scope, ".")

    case List.last(parts) do
      nil ->
        :unparseable

      last ->
        if function_segment?(last) do
          {:function_scope, parts |> Enum.drop(-1) |> Enum.join("."), last}
        else
          {:module_scope, scope}
        end
    end
  end

  defp parse_scope(_), do: :unparseable

  defp function_segment?(segment) do
    case String.first(segment) do
      nil -> false
      ch -> ch == String.downcase(ch) or ch == "_"
    end
  end

  # ============================================================================
  # Three-path arity resolution
  # ============================================================================
  #
  # Credo reports `filename` relative to the project; `FunctionIndex`
  # matches it against the index's absolute paths.
  #
  # 1. Line-range resolution (`FunctionIndex.resolve/3`).
  #    - One function name covers the line: attach to it (the first
  #      arity when several clauses or arities of that name match).
  #    - Different names cover the line: ambiguous; module-only attach
  #      with :resolution_ambiguous flag.
  # 2. All-arities fallback: no function covers the line but scope parses
  #    to Module.function: attach to the first arity of that name in the
  #    file.
  # 3. Module-only: no function of that name in the file.

  defp resolve_function(base, module, function, issue, index) do
    file = issue["filename"]

    case FunctionIndex.resolve(index, file, issue["line_no"]) do
      {:function, entry} ->
        attach(base, entry)

      {:module_ambiguous, _file_module} ->
        Map.merge(base, %{scope: :module, module: module, resolution_ambiguous: true})

      {:module, _file_module} ->
        all_arities_or_module(base, module, function, index, file)
    end
  end

  defp all_arities_or_module(base, module, function, index, file) do
    index
    |> FunctionIndex.functions_in(file)
    |> Enum.find(&(&1.module == module and &1.function == function))
    |> case do
      nil -> Map.merge(base, %{scope: :module, module: module})
      entry -> attach(base, entry)
    end
  end

  defp attach(base, entry) do
    Map.merge(base, %{
      scope: :function,
      module: entry.module,
      function: entry.function,
      arity: entry.arity
    })
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  defp drop_nil_keys(map, keys) do
    Enum.reduce(keys, map, fn key, acc ->
      case Map.get(acc, key) do
        nil -> Map.delete(acc, key)
        _ -> acc
      end
    end)
  end
end
