defmodule Giulia.Enrichment.Ingest do
  @moduledoc """
  Orchestrator for enrichment ingestion. Resolves the source module
  via `Giulia.Enrichment.Registry`, parses the payload, replaces prior
  findings via `Writer.replace_for/3`, and emits telemetry.

  Telemetry events (day-one, not a follow-up):

    - `[:giulia, :enrichment, :ingest]` — successful ingest
      measurements: `%{count, duration_ms, replaced}`
      metadata: `%{tool, project}`

    - `[:giulia, :enrichment, :parse_error]` — source parser failed
      measurements: `%{count: 1}`
      metadata: `%{tool, project, reason}`
  """

  alias Giulia.Enrichment.{Registry, Writer}

  require Logger

  @type result ::
          {:ok,
           %{
             tool: atom(),
             ingested: non_neg_integer(),
             targets: non_neg_integer(),
             replaced: non_neg_integer()
           }}
          | {:error, term()}

  @doc """
  Validate the inputs of an enrichment ingest. Single source of truth
  for the validation cascade shared between HTTP `POST /api/index/enrichment`
  and the MCP `index_enrichment` tool, which then check that the project is
  indexed and call `run/3` with the resolved paths.

  Returns:
    * `{:ok, project_path, payload_path}` — both resolved to absolute paths
    * `{:error, {:invalid_tool, _}}` — tool string empty or non-binary
    * `{:error, {:invalid_project, project}}` — project path missing or
      didn't resolve to a directory
    * `{:error, {:invalid_payload_path, payload_path}}` — payload path empty
    * `{:error, {:payload_path_not_under_root, payload_path}}` — payload
      not under any allowed root from `ScanConfig.enrichment_payload_roots/0`
    * `{:error, {:payload_not_regular_file, payload_path}}` — path is a
      directory or symlink to one
  """
  @spec validate(term(), term(), term()) ::
          {:ok, String.t(), String.t()}
          | {:error,
             {:invalid_tool, term()}
             | {:invalid_project, term()}
             | {:invalid_payload_path, term()}
             | {:payload_path_not_under_root, String.t()}
             | {:payload_not_regular_file, String.t()}}
  def validate(tool, project, payload_path) do
    with :ok <- validate_tool(tool),
         {:ok, resolved_project} <- validate_project(project),
         {:ok, resolved_payload} <- validate_payload_path(payload_path, resolved_project) do
      {:ok, resolved_project, resolved_payload}
    end
  end

  defp validate_tool(tool) when is_binary(tool) and tool != "", do: :ok
  defp validate_tool(other), do: {:error, {:invalid_tool, other}}

  defp validate_project(project) when is_binary(project) and project != "" do
    resolved = Giulia.Core.PathMapper.resolve_path(project)

    cond do
      not is_binary(resolved) or resolved == "" ->
        {:error, {:invalid_project, project}}

      not File.dir?(resolved) ->
        {:error, {:invalid_project, project}}

      true ->
        {:ok, resolved}
    end
  end

  defp validate_project(other), do: {:error, {:invalid_project, other}}

  defp validate_payload_path("", _resolved_project),
    do: {:error, {:invalid_payload_path, ""}}

  defp validate_payload_path(payload_path, resolved_project) when is_binary(payload_path) do
    # Resolve relative payload paths against the project dir once, then use the
    # absolute form for every downstream step (allow-list check, regular-file
    # check, and the parse read in `run/3`). Errors still report the raw path
    # the caller sent. Returns `{:ok, absolute_payload}` so `run/3` reads the
    # resolved file rather than re-resolving a relative path against cwd.
    resolved_payload = Path.expand(payload_path, resolved_project)

    cond do
      Giulia.Context.ScanConfig.validate_enrichment_payload_path(
        resolved_payload,
        resolved_project
      ) != :ok ->
        {:error, {:payload_path_not_under_root, payload_path}}

      not File.regular?(resolved_payload) ->
        {:error, {:payload_not_regular_file, payload_path}}

      true ->
        {:ok, resolved_payload}
    end
  end

  defp validate_payload_path(other, _resolved_project),
    do: {:error, {:invalid_payload_path, other}}

  @doc """
  Run an enrichment ingest. Returns `{:ok, summary}` on success or
  `{:error, reason}` on parse failure / unknown tool. Protocol layers
  call `validate/3` first; direct callers (tests, in-process callers) may
  use this when inputs are already trusted. Locations resolve to
  functions only when the project is indexed: with no index every finding
  attaches to a module.
  """
  @spec run(atom() | String.t(), String.t(), String.t()) :: result()
  def run(tool, project_path, payload_path)
      when is_binary(project_path) and is_binary(payload_path) do
    started = System.monotonic_time(:millisecond)

    with {:ok, source_mod} <- Registry.fetch_source(tool),
         tool_atom = source_mod.tool_name(),
         {:ok, findings} <- source_mod.parse(payload_path, project_path),
         {:ok, %{targets: targets, findings: persisted, replaced: replaced}} <-
           Writer.replace_for(tool_atom, project_path, findings) do
      duration = System.monotonic_time(:millisecond) - started

      # The finding set changed, so the cached dead_code result (the only
      # cached analysis that embeds enrichment findings) is now stale. We do
      # NOT invalidate it with a direct call here: Knowledge.Store already
      # transitively reaches Enrichment.Ingest, so an Enrichment -> Knowledge
      # call edge would close a large dependency cycle. Instead, the invalidation
      # rides this telemetry event — Giulia.Knowledge.Store attaches a handler at
      # startup. Runtime coupling via the event bus, no compile-time edge.
      :telemetry.execute(
        [:giulia, :enrichment, :ingest],
        %{count: persisted, targets: targets, duration_ms: duration, replaced: replaced},
        %{tool: tool_atom, project: project_path}
      )

      {:ok, %{tool: tool_atom, ingested: persisted, targets: targets, replaced: replaced}}
    else
      :error ->
        :telemetry.execute(
          [:giulia, :enrichment, :parse_error],
          %{count: 1},
          %{tool: tool, project: project_path, reason: :unknown_tool}
        )

        {:error, {:unknown_tool, tool}}

      {:error, reason} = err ->
        :telemetry.execute(
          [:giulia, :enrichment, :parse_error],
          %{count: 1},
          %{tool: tool, project: project_path, reason: reason}
        )

        err
    end
  end
end
