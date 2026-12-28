defmodule Giulia.Daemon.Routers.Advisories do
  @moduledoc """
  The one route that changes the advisory database
  (`Giulia.Advisories.Database`).

  Forwarded from `/api/advisories`. The route carries no `@skill`: it is not
  listed in discovery and not offered over MCP, because whether a dump that lost
  many records can be trusted is for a person to decide. That hides the route and
  does not protect it: any program that reaches the port can call it.
  """

  use Giulia.Daemon.SkillRouter

  import Giulia.Daemon.ProjectRequests

  alias Giulia.Advisories.Database

  post "/accept" do
    changing(conn, fn conn ->
      with {:ok, etag} <- etag(conn.body_params),
           {:ok, current} <- Database.accept(etag) do
        send_json(conn, 200, Map.take(current, [:records, :checked_at, :dump_date, :accepted]))
      end
    end)
  end

  match _ do
    send_json(conn, 404, %{error: "not found"})
  end

  defp etag(%{"etag" => etag} = body) when is_binary(etag) and map_size(body) == 1,
    do: {:ok, etag}

  defp etag(_body), do: {:error, {:invalid, "the body must be {\"etag\": \"...\"}"}}
end
