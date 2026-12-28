defmodule Giulia.Daemon.Endpoint do
  @moduledoc """
  HTTP API endpoint for the Giulia daemon.

  Replaces Erlang distribution with simple HTTP/JSON - works reliably
  across Docker boundaries without EPMD drama.

  Build 94: Routes split into domain sub-routers under Giulia.Daemon.Routers.
  Build 98: Discovery router added (9 total sub-routers).
  This module retains only core routes (health, status, projects) and forwards
  all domain-specific requests to sub-routers.
  """

  use Plug.Router
  import Giulia.Daemon.Helpers

  # Global Logic Tap — every HTTP request emits telemetry (Build 96)
  plug(Plug.Telemetry, event_prefix: [:giulia, :http])
  plug(Plug.Logger)
  plug(:match)
  plug(:fetch_query_params)
  plug(:maybe_parse_body)
  plug(:index_freshness_header)
  plug(:dispatch)

  # Skip Plug.Parsers for /mcp — Anubis StreamableHTTP reads the raw body itself.
  # Plug.Parsers consumes the body stream, leaving nothing for Anubis to read.
  defp maybe_parse_body(%{path_info: ["mcp" | _]} = conn, _opts), do: conn

  defp maybe_parse_body(conn, _opts) do
    Plug.Parsers.call(
      conn,
      Plug.Parsers.init(
        parsers: [:json],
        pass: ["application/json", "text/*", "multipart/*"],
        json_decoder: Jason
      )
    )
  end

  # A response for an indexed project (`path` in the query or JSON body)
  # carries `x-giulia-index-stale`: the number of files changed, added or
  # deleted since its scan (`Giulia.Context.Freshness`), absent when none;
  # and `x-giulia-index-refreshing: true` while a refresh runs.
  # MCP responses carry the same report in the tool result's `_meta`.
  defp index_freshness_header(%{path_info: ["mcp" | _]} = conn, _opts), do: conn

  defp index_freshness_header(conn, _opts) do
    # A request naming a project makes it active for live re-indexing.
    Giulia.Context.LiveReindex.touch(path_param(conn))

    register_before_send(conn, fn conn ->
      case Giulia.Context.Freshness.report(path_param(conn)) do
        nil -> conn
        report -> conn |> stale_header(report) |> refreshing_header(report)
      end
    end)
  end

  defp stale_header(conn, %{stale: n}) when n > 0,
    do: put_resp_header(conn, "x-giulia-index-stale", "#{n}")

  defp stale_header(conn, _report), do: conn

  # A refresh is bringing the index up to date in the background; until it
  # completes, answers come from the previous index.
  defp refreshing_header(conn, %{refreshing: true}),
    do: put_resp_header(conn, "x-giulia-index-refreshing", "true")

  defp refreshing_header(conn, _report), do: conn

  defp path_param(conn) do
    raw =
      case conn.body_params do
        %{"path" => path} when is_binary(path) -> path
        _ -> conn.query_params["path"]
      end

    if is_binary(raw) and raw != "", do: Giulia.Core.PathMapper.resolve_path(raw)
  end

  # ============================================================================
  # MCP Endpoint (Model Context Protocol — Streamable HTTP transport)
  # ============================================================================

  forward("/mcp", to: Giulia.Daemon.Plugs.McpForward)

  # ============================================================================
  # Sub-Router Forwards
  # ============================================================================

  forward("/api/index", to: Giulia.Daemon.Routers.Index)
  forward("/api/search", to: Giulia.Daemon.Routers.Search)
  forward("/api/knowledge", to: Giulia.Daemon.Routers.Knowledge)
  forward("/api/runtime", to: Giulia.Daemon.Routers.Runtime)
  forward("/api/intelligence", to: Giulia.Daemon.Routers.Intelligence)
  forward("/api/briefing", to: Giulia.Daemon.Routers.Intelligence)
  forward("/api/brief", to: Giulia.Daemon.Routers.Intelligence)
  forward("/api/plan", to: Giulia.Daemon.Routers.Intelligence)
  forward("/api/monitor", to: Giulia.Daemon.Routers.Monitor)
  forward("/api/projects/sources", to: Giulia.Daemon.Routers.Projects)
  forward("/api/projects/credentials", to: Giulia.Daemon.Routers.Credentials)
  forward("/api/advisories", to: Giulia.Daemon.Routers.Advisories)
  forward("/api/discovery", to: Giulia.Daemon.Routers.Discovery)

  # ============================================================================
  # Core Routes (stay in Endpoint)
  # ============================================================================

  # Health check
  get "/health" do
    send_resp(
      conn,
      200,
      Jason.encode!(%{
        status: "ok",
        node: node(),
        version: Giulia.Version.short_version(),
        paths: Giulia.Core.PathMapper.diagnostics()
      })
    )
  end

  # Lightweight ping endpoint
  post "/api/ping" do
    case conn.body_params do
      %{"path" => path} ->
        resolved_path = Giulia.Core.PathMapper.resolve_path(path)

        case Giulia.Core.ContextManager.get_context(resolved_path) do
          {:ok, _context_pid} ->
            send_json(conn, 200, %{status: "ok", path: resolved_path})

          {:needs_init, _} ->
            send_json(conn, 200, %{status: "needs_init", path: resolved_path})

          {:error, reason} ->
            send_json(conn, 200, %{status: "error", error: inspect(reason)})
        end

      _ ->
        send_json(conn, 400, %{error: "Missing required field: path"})
    end
  end

  # Status endpoint
  get "/api/status" do
    status = %{
      node: node(),
      started_at: Application.get_env(:giulia, :started_at, DateTime.utc_now()),
      uptime_seconds: 0,
      active_projects: length(Giulia.Core.ContextManager.list_projects())
    }

    send_json(conn, 200, status)
  end

  # List projects — union of supervised ProjectContexts (from /api/init) and
  # scanned-only projects that have graph data but no ProjectContext yet.
  get "/api/projects" do
    supervised =
      Enum.map(Giulia.Core.ContextManager.list_projects(), fn project ->
        Map.update(project, :pid, nil, &inspect/1)
      end)

    supervised_paths = MapSet.new(supervised, & &1.path)

    scanned_extras =
      Giulia.Knowledge.Store.list_projects()
      |> Enum.reject(&MapSet.member?(supervised_paths, &1))
      |> Enum.map(fn path ->
        %{path: path, pid: nil, alive: true, started_at: nil, source: :scanned}
      end)

    send_json(conn, 200, %{projects: supervised ++ scanned_extras})
  end

  # Initialize project
  post "/api/init" do
    path = conn.body_params["path"]
    opts = conn.body_params["opts"] || %{}

    resolved_path = Giulia.Core.PathMapper.resolve_path(path)

    cond do
      not is_binary(resolved_path) or resolved_path == "" ->
        send_json(conn, 422, %{
          error: "Missing or invalid :path",
          received: path
        })

      not File.dir?(resolved_path) ->
        # Fail loud and early — a path that doesn't resolve to a real
        # directory will silently no-op at scan time and leave the
        # caller wondering why nothing got indexed.
        send_json(conn, 422, %{
          error: "Path does not exist or is not a directory",
          path: resolved_path,
          received: path
        })

      true ->
        case Giulia.Core.ContextManager.init_project(resolved_path, opts) do
          {:ok, _} ->
            send_json(conn, 200, %{status: "initialized", path: resolved_path})

          {:error, reason} ->
            send_json(conn, 400, %{error: inspect(reason)})
        end
    end
  end

  # Debug: Show current path mappings
  get "/api/debug/paths" do
    mappings = Giulia.Core.PathMapper.list_mappings()
    in_container = Giulia.Core.PathMapper.in_container?()

    send_json(conn, 200, %{
      in_container: in_container,
      mappings:
        Enum.map(mappings, fn {host, container} ->
          %{host: host, container: container}
        end)
    })
  end

  # Suppress browser favicon 404s
  get "/favicon.ico" do
    # Minimal 1x1 transparent ICO (62 bytes)
    ico =
      <<0, 0, 1, 0, 1, 0, 1, 1, 0, 0, 1, 0, 32, 0, 40, 0, 0, 0, 22, 0, 0, 0, 40, 0, 0, 0, 1, 0, 0,
        0, 2, 0, 0, 0, 1, 0, 32, 0, 0, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0>>

    conn
    |> put_resp_content_type("image/x-icon")
    |> put_resp_header("cache-control", "public, max-age=604800")
    |> send_resp(200, ico)
  end

  match _ do
    send_resp(conn, 404, Jason.encode!(%{error: "not found"}))
  end
end
