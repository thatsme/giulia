defmodule Giulia.Daemon.ProjectRequests do
  @moduledoc """
  What the routes of project sources and of their tokens share: the status of
  each error, and the refusal of requests a web page could send.

  The API has no login, so a page open in a browser that reaches the daemon
  could send requests to it. A request that changes something is accepted only
  as JSON or without a body, and never with the `Origin` of another host. Every
  request must name the daemon by a known host (`Giulia.Daemon.KnownHost`).
  """

  import Giulia.Daemon.Helpers, only: [send_json: 3]
  import Plug.Conn, only: [get_req_header: 2]

  alias Giulia.Daemon.KnownHost

  @doc "Send the answer of `fun`: a connection it answered on, or an error."
  @spec answer(Plug.Conn.t(), (Plug.Conn.t() -> Plug.Conn.t() | {:error, {atom(), String.t()}})) ::
          Plug.Conn.t()
  def answer(conn, fun) do
    result = if KnownHost.known?(conn.host), do: fun.(conn), else: unknown_host()

    case result do
      %Plug.Conn{} = conn -> conn
      {:error, {kind, message}} -> send_json(conn, status(kind), %{error: message})
    end
  end

  @doc "`answer/2` for a request that changes something, refused when a web page could have sent it."
  @spec changing(Plug.Conn.t(), (Plug.Conn.t() ->
                                   Plug.Conn.t() | {:error, {atom(), String.t()}})) ::
          Plug.Conn.t()
  def changing(conn, fun) do
    answer(conn, fn conn ->
      cond do
        foreign_origin?(conn) -> {:error, {:forbidden, "refused: request from another site"}}
        untyped_body?(conn) -> {:error, {:media_type, "the body must be application/json"}}
        true -> fun.(conn)
      end
    end)
  end

  defp unknown_host, do: {:error, {:forbidden, KnownHost.refusal()}}

  defp foreign_origin?(conn) do
    case get_req_header(conn, "origin") do
      [] -> false
      [origin] -> String.replace(origin, ~r{\Ahttps?://}, "") != host(conn)
      _ -> true
    end
  end

  defp host(conn), do: List.first(get_req_header(conn, "host"), conn.host)

  # A body of another type never gets here: the parser of the router answers
  # 415. One without a type passes it unread.
  defp untyped_body?(conn) do
    get_req_header(conn, "content-type") == [] and
      (get_req_header(conn, "content-length") not in [[], ["0"]] or
         get_req_header(conn, "transfer-encoding") != [])
  end

  defp status(:invalid), do: 422
  defp status(:not_found), do: 404
  defp status(:conflict), do: 409
  defp status(:forbidden), do: 403
  defp status(:disabled), do: 403
  defp status(:media_type), do: 415
  defp status(:io), do: 500
end
