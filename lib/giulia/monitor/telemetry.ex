defmodule Giulia.Monitor.Telemetry do
  @moduledoc """
  Attaches the `:telemetry` handler for the Giulia daemon's HTTP events,
  `[:giulia, :http, :start | :stop]` from `Plug.Telemetry`: every REST call
  crossing the HTTP boundary is recorded in `Giulia.Monitor.Store` with its
  method, path, query params, status, duration and response body
  (truncated at 5 KB). Of a request about access tokens neither the query
  string nor the answer is recorded.
  """

  @max_response_size 5_000

  # HTTP skin events (from Plug.Telemetry)
  @http_events [
    [:giulia, :http, :start],
    [:giulia, :http, :stop]
  ]

  @doc "Attach the HTTP telemetry handler. Call once after supervisor starts."
  @spec attach() :: :ok
  def attach do
    # Remote capture (`&__MODULE__.fun/4`): telemetry warns that a local
    # capture costs a performance penalty on every event.
    :telemetry.attach_many(
      "giulia-monitor-http",
      @http_events,
      &__MODULE__.handle_http_event/4,
      nil
    )
  end

  # ============================================================================
  # HTTP Skin Handler (Build 96)
  # ============================================================================

  @doc false
  @spec handle_http_event(list(), map(), map(), term()) :: :ok
  # http.start carries no useful data — only http.stop has status, duration, body.
  def handle_http_event([:giulia, :http, :start], _measurements, _meta, _config), do: :ok

  def handle_http_event([:giulia, :http, :stop], measurements, %{conn: conn}, _config) do
    duration_ms = System.convert_time_unit(measurements[:duration], :native, :millisecond)

    # Extract response body, safely truncate
    resp_body = extract_response_body(conn)

    # Extract project path from query params for scoping
    project = extract_project_param(conn)

    Giulia.Monitor.Store.push(%{
      event: "giulia.http.stop",
      measurements: %{duration_ms: duration_ms},
      metadata: %{
        method: conn.method,
        path: conn.request_path,
        query_string: if(private?(conn), do: "", else: conn.query_string),
        status: conn.status,
        resp_body: if(private?(conn), do: nil, else: resp_body),
        project: project
      },
      timestamp: DateTime.utc_now()
    })
  end

  def handle_http_event(_event, _measurements, _metadata, _config), do: :ok

  # ============================================================================
  # Helpers
  # ============================================================================

  # A forwarded route has moved the start of its path to script_name.
  defp private?(%{script_name: script_name, path_info: path_info}),
    do: match?(["api", "projects", "credentials" | _], script_name ++ path_info)

  defp private?(_conn), do: false

  defp extract_project_param(conn) do
    case conn.query_string do
      "" -> nil
      qs ->
        case URI.decode_query(qs) do
          %{"path" => path} when is_binary(path) and path != "" ->
            Giulia.Core.PathMapper.resolve_path(path)
          _ -> nil
        end
    end
  rescue
    _ -> nil
  end

  defp extract_response_body(conn) do
    case conn.resp_body do
      nil -> nil
      body when is_binary(body) -> truncate(body, @max_response_size)
      body when is_list(body) ->
        body |> IO.iodata_to_binary() |> truncate(@max_response_size)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp truncate(str, max) when byte_size(str) <= max, do: str
  defp truncate(str, max), do: String.slice(str, 0, max) <> "... [truncated]"
end
