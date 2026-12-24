defmodule Giulia.Daemon.Routers.Credentials do
  @moduledoc """
  Routes of the access tokens for private repositories
  (`Giulia.Projects.Credentials`).

  Forwarded from `/api/projects/credentials`. A token is accepted in the body
  of a `PUT` and never returned. The routes carry no `@skill`: they are not
  listed in discovery and not offered over MCP. The request feed keeps neither
  their query string nor their answer (`Giulia.Monitor.Telemetry`).
  """

  use Giulia.Daemon.SkillRouter

  import Giulia.Daemon.ProjectRequests

  alias Giulia.Projects.{Sources, Token}

  get "/" do
    answer(conn, fn conn ->
      with {:ok, credentials} <- Sources.credentials(),
           do: send_json(conn, 200, %{credentials: credentials, count: length(credentials)})
    end)
  end

  put "/:name" do
    changing(conn, fn conn ->
      with {:ok, token} <- token(conn.body_params),
           :ok <- Sources.put_credential(name, token),
           do: send_resp(conn, 204, "")
    end)
  end

  delete "/:name" do
    changing(conn, fn conn ->
      with :ok <- Sources.delete_credential(name), do: send_resp(conn, 204, "")
    end)
  end

  match _ do
    send_json(conn, 404, %{error: "not found"})
  end

  defp token(%{"token" => text} = body) when map_size(body) == 1, do: Token.new(text)
  defp token(_body), do: {:error, {:invalid, "the body must be {\"token\": \"...\"}"}}
end
