defmodule Giulia.Daemon.Consistency do
  @moduledoc """
  Answers that read a project's index come from one consistent index.

  A request reads the index through many separate lookups (ASTs, file
  list, graph, metric caches). If a scan or a refresh changes the index
  while the request runs, those lookups can mix the old index and the new
  one. The index generation (`Giulia.Context.Generation`) is a seqlock for
  this: the generation is recorded before the handler runs, and a
  successful (2xx) answer is sent only if the generation is unchanged and
  even when the answer is about to go out. Otherwise the request is run
  again from the start, after the change completes, up to 3 times in
  all; then it answers 409 asking the client to retry.

  Only requests that read are guarded: every `GET`, and the `POST`
  endpoints that read only (`briefing/preflight`, `plan/validate`,
  `knowledge/pre_impact_check`). And only while the project is ready
  (`idle` with an index): during a scan, the endpoints that need the index
  answer their own 409 and the others (the index status a client polls,
  runtime, discovery) answer normally; holding them back would make a
  status poll fail for the whole scan. A refresh keeps the project `idle`,
  so its write is guarded, and a request that started before a scan is
  run again once, unguarded, after the scan has taken over.
  A request that changes state (a scan, an ingest, a transaction) is never
  run twice. Non-2xx answers (400, 404, the "scan in progress" 409) pass
  unchanged: they carry no index data.

  REST: `Giulia.Daemon.SkillRouter` wraps every sub-router in `call/2`.
  MCP: `Giulia.MCP.Server` wraps every tool call in `run_tool/3`.
  """

  require Logger

  alias Giulia.Context.Generation

  @max_attempts 3
  @read_only_posts ~w(/api/briefing/preflight /api/plan/validate /api/knowledge/pre_impact_check)
  @wait_step_ms 10
  @wait_max_ms 2_000

  defmodule IndexChanged do
    @moduledoc false
    defexception message: "index changed during the request"
  end

  @doc """
  True when the endpoint (`"GET /api/..."`) only reads, so it is guarded
  and may be run again.
  """
  @spec guarded?(String.t()) :: boolean()
  def guarded?("GET " <> _path), do: true
  def guarded?("POST " <> path), do: path in @read_only_posts
  def guarded?(_endpoint), do: false

  @doc """
  The project a REST request is about: `path` in the JSON body or the
  query, resolved to its container path; `nil` without one.
  """
  @spec project_path(Plug.Conn.t()) :: String.t() | nil
  def project_path(conn) do
    raw =
      case {conn.body_params, conn.query_params} do
        {%{"path" => path}, _} when is_binary(path) -> path
        {_, %Plug.Conn.Unfetched{}} -> nil
        {_, query} -> query["path"]
      end

    if is_binary(raw) and raw != "", do: Giulia.Core.PathMapper.resolve_path(raw)
  end

  @doc """
  Run a REST request through `handle` (the sub-router's own `call/2`),
  guarded as described in the module doc.
  """
  @spec call(Plug.Conn.t(), (Plug.Conn.t() -> Plug.Conn.t())) :: Plug.Conn.t()
  def call(conn, handle) do
    with true <- guarded?(conn.method <> " " <> conn.request_path),
         project when is_binary(project) <- project_path(conn) do
      attempt_rest(conn, project, handle, 1)
    else
      _ -> handle.(conn)
    end
  end

  defp attempt_rest(conn, project, handle, attempt) do
    if ready?(project),
      do: guarded_rest(conn, project, handle, attempt),
      else: handle.(conn)
  end

  defp guarded_rest(conn, project, handle, attempt) do
    generation = Generation.current(project)
    guarded = Plug.Conn.register_before_send(conn, &refuse_if_changed(&1, project, generation))

    try do
      handle.(guarded)
    rescue
      e in [IndexChanged, Plug.Conn.WrapperError] ->
        if index_changed?(e),
          do: retry_rest(conn, project, handle, attempt),
          else: reraise(e, __STACKTRACE__)
    end
  end

  defp retry_rest(conn, project, handle, attempt) when attempt < @max_attempts do
    wait_until_stable(project)
    attempt_rest(conn, project, handle, attempt + 1)
  end

  defp retry_rest(conn, project, _handle, _attempt) do
    Logger.warning(
      "[Consistency] #{conn.method} #{conn.request_path}: index of #{project} kept changing"
    )

    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(409, Jason.encode!(changed_body(project)))
  end

  defp refuse_if_changed(%Plug.Conn{status: status} = conn, project, generation)
       when status in 200..299 do
    if Generation.stable?(project, generation), do: conn, else: raise(IndexChanged)
  end

  defp refuse_if_changed(conn, _project, _generation), do: conn

  defp index_changed?(%IndexChanged{}), do: true
  defp index_changed?(%Plug.Conn.WrapperError{reason: %IndexChanged{}}), do: true
  defp index_changed?(_other), do: false

  @doc """
  Run an MCP tool call (`fun`, returning `{:ok, result}` or
  `{:error, message}`) for the tool of `endpoint`, guarded as described in
  the module doc. `args` carry the project as `"path"`.
  """
  @spec run_tool(String.t() | nil, map(), (-> term())) :: term()
  def run_tool(endpoint, args, fun) do
    with endpoint when is_binary(endpoint) <- endpoint,
         true <- guarded?(endpoint),
         %{"path" => raw} when is_binary(raw) and raw != "" <- args do
      attempt_tool(Giulia.Core.PathMapper.resolve_path(raw), fun, 1)
    else
      _ -> fun.()
    end
  end

  defp attempt_tool(project, fun, attempt) do
    if ready?(project), do: guarded_tool(project, fun, attempt), else: fun.()
  end

  defp guarded_tool(project, fun, attempt) do
    generation = Generation.current(project)

    case fun.() do
      {:ok, _} = ok ->
        cond do
          Generation.stable?(project, generation) ->
            ok

          attempt < @max_attempts ->
            wait_until_stable(project)
            attempt_tool(project, fun, attempt + 1)

          true ->
            Logger.warning("[Consistency] MCP tool: index of #{project} kept changing")
            {:error, changed_body(project).error <> " " <> changed_body(project).hint}
        end

      other ->
        other
    end
  end

  defp changed_body(project) do
    %{
      error: "the index of #{project} changed during the request",
      hint: "the project is being re-indexed; retry the request"
    }
  end

  defp ready?(project) do
    match?(%{status: :idle, file_count: n} when n > 0, Giulia.Context.Indexer.status(project))
  end

  # A change on the index is short (a refresh writes in milliseconds) or
  # gated (a scan answers 409 until it completes): wait for the generation
  # to be even again, or for a scan to have taken over, briefly, then let
  # the next attempt decide.
  defp wait_until_stable(project, waited \\ 0) do
    if rem(Generation.current(project), 2) == 1 and waited < @wait_max_ms and ready?(project) do
      Process.sleep(@wait_step_ms)
      wait_until_stable(project, waited + @wait_step_ms)
    else
      :ok
    end
  end
end
