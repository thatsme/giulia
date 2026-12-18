defmodule Giulia.Enrichment.Reader do
  @moduledoc """
  Read-side of the enrichment store. Consumers (`pre_impact_check`,
  the dedicated `/api/intelligence/enrichments` endpoint) call these
  functions to attach tool findings to function vertices and module
  vertices at query time.

  Returns distinguish "never ingested for this project" (`%{}`) from
  "ingested, no findings on this MFA" (`%{credo: []}`). Different
  signals — consumers can act differently on each.
  """

  alias Giulia.Persistence.Store

  @type project_path :: String.t()
  @type mfa_string :: String.t()
  @type module_name :: String.t()
  @type findings_by_tool :: %{atom() => [map()]}

  @doc """
  Returns the per-tool findings map for a function MFA in the form
  `"Mod.Sub.fn/N"`. Empty map when no tool has been ingested for this
  project; map with empty lists when tools have been ingested but none
  matched this MFA.
  """
  @spec fetch_for_mfa(project_path(), mfa_string()) :: findings_by_tool()
  def fetch_for_mfa(project_path, mfa) when is_binary(project_path) and is_binary(mfa) do
    tools = tools_ingested(project_path)
    fetch_targets(project_path, tools, mfa)
  end

  @doc """
  Returns the per-tool findings map for a module-scoped vertex.
  Same `%{}` vs `%{tool: []}` distinction as `fetch_for_mfa/2`.
  """
  @spec fetch_for_module(project_path(), module_name()) :: findings_by_tool()
  def fetch_for_module(project_path, module)
      when is_binary(project_path) and is_binary(module) do
    tools = tools_ingested(project_path)
    fetch_targets(project_path, tools, module)
  end

  @doc """
  Returns the set of tool names with at least one ingested run for
  this project. Walks the registered source list and probes each tool's
  per-project key range. Used by consumers to short-circuit: no point
  asking per-MFA when the project has never been enriched.
  """
  @spec tools_ingested(project_path()) :: [atom()]
  def tools_ingested(project_path) when is_binary(project_path) do
    case Store.get_db(project_path) do
      {:ok, db} ->
        Giulia.Enrichment.Registry.sources()
        |> Map.keys()
        |> Enum.filter(fn tool -> tool_has_findings?(db, tool, project_path) end)

      _ ->
        []
    end
  end

  @doc """
  The ingests of this project, one per tool, sorted by tool: when the last
  one ran, how many findings it stored, and how many per check. `run_at`
  and `findings` are `nil`, `by_check` empty, for an ingest recorded
  before the daemon kept them.
  """
  @spec ingests(project_path()) :: [
          %{
            tool: atom(),
            run_at: DateTime.t() | nil,
            findings: non_neg_integer() | nil,
            by_check: %{String.t() => non_neg_integer()}
          }
        ]
  def ingests(project_path) when is_binary(project_path) do
    case Store.get_db(project_path) do
      {:ok, db} ->
        Giulia.Enrichment.Registry.sources()
        |> Map.keys()
        |> Enum.sort()
        |> Enum.flat_map(fn tool ->
          case CubDB.get(db, {:enrichment, tool, project_path, :__ingested__}) do
            nil -> []
            %{run_at: at, findings: n} = s -> [ingest(tool, at, n, Map.get(s, :by_check, %{}))]
            _recorded -> [ingest(tool, nil, nil, %{})]
          end
        end)

      _ ->
        []
    end
  end

  defp ingest(tool, run_at, findings, by_check),
    do: %{tool: tool, run_at: run_at, findings: findings, by_check: by_check}

  @doc """
  The findings on a module and on each of its own functions (not those of
  modules nested in it), per ingested tool. Same `%{}` vs `%{tool: []}`
  distinction as `fetch_for_mfa/2`.
  """
  @spec fetch_for_module_and_functions(project_path(), module_name()) :: findings_by_tool()
  def fetch_for_module_and_functions(project_path, module)
      when is_binary(project_path) and is_binary(module) do
    with [_ | _] = tools <- tools_ingested(project_path),
         {:ok, db} <- Store.get_db(project_path) do
      Map.new(tools, fn tool ->
        own = CubDB.get(db, {:enrichment, tool, project_path, module}, [])
        {tool, own ++ function_findings(db, tool, project_path, module)}
      end)
    else
      _ -> %{}
    end
  end

  # "Mod.fn/N" keys sort between "Mod." and "Mod/" ("." < "/"); the
  # sentinel's atom key sorts before every string.
  defp function_findings(db, tool, project_path, module) do
    prefix = module <> "."

    db
    |> CubDB.select(
      min_key: {:enrichment, tool, project_path, prefix},
      max_key: {:enrichment, tool, project_path, module <> "/"}
    )
    |> Enum.filter(fn {{_, _, _, target}, _} -> own_function?(target, prefix) end)
    |> Enum.flat_map(fn {_key, findings} -> findings end)
  end

  defp own_function?(target, prefix) do
    [name | _] = target |> String.replace_prefix(prefix, "") |> String.split("/")
    not String.contains?(name, ".")
  end

  defp tool_has_findings?(db, tool, project_path) do
    # Sentinel marker is written by Writer.replace_for/3 on every ingest
    # — including empty ingests — so this distinguishes "never ran" from
    # "ran, produced zero findings."
    CubDB.has_key?(db, {:enrichment, tool, project_path, :__ingested__})
  end

  defp fetch_targets(_project_path, [], _target), do: %{}

  defp fetch_targets(project_path, tools, target) do
    case Store.get_db(project_path) do
      {:ok, db} ->
        Enum.into(tools, %{}, fn tool ->
          key = {:enrichment, tool, project_path, target}
          {tool, CubDB.get(db, key, [])}
        end)

      _ ->
        %{}
    end
  end
end
