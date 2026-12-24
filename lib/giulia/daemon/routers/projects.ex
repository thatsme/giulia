defmodule Giulia.Daemon.Routers.Projects do
  @moduledoc """
  Routes of the project sources: the GitHub repositories the worker clones,
  updates and scans itself (`Giulia.Projects.Sources`).

  Forwarded from `/api/projects/sources` — paths here are relative to that
  prefix. Every route answers 403 unless `GIULIA_MANAGED_PROJECTS=true`.

  The API has no login, so a page open in a browser that reaches the daemon
  could send requests to it. A request that changes something is accepted only
  as JSON or without a body, and never with the `Origin` of another host.
  """

  use Giulia.Daemon.SkillRouter

  alias Giulia.Projects.Sources

  @name_param %{required: true, in: "path", doc: "Folder name under the projects root"}
  @refusals "403 when GIULIA_MANAGED_PROJECTS is not true, or for a foreign Origin; " <>
              "415 for a body that is not JSON."

  @skill %{
    intent: "List the project sources: GitHub repositories cloned and kept up to date",
    endpoint: "GET /api/projects/sources",
    params: %{},
    returns:
      "JSON {sources: [{name, url, branch, path, state, commit, analysable, last_update, " <>
        "next_update, error}], count}. state: waiting, cloning, updating, scanning, " <>
        "up_to_date or failed.",
    notes: "403 when GIULIA_MANAGED_PROJECTS is not true.",
    category: "projects"
  }
  get "/" do
    managed(conn, fn conn ->
      with {:ok, sources} <- Sources.list(),
           do: send_json(conn, 200, %{sources: sources, count: length(sources)})
    end)
  end

  @skill %{
    intent: "Add a public GitHub repository as a project, or change its address or branch",
    endpoint: "PUT /api/projects/sources/:name",
    params: %{
      name: @name_param,
      url: %{required: true, in: "body", doc: "https://github.com/<owner>/<repository>"},
      branch: %{required: false, in: "body", doc: "Branch; the default branch when absent"}
    },
    returns: "JSON {source}. 202: the clone, update and scan go on in the background.",
    notes:
      "409 when the folder exists or holds another repository; 422 for invalid input. #{@refusals}",
    category: "projects"
  }
  put "/:name" do
    changing(conn, fn conn ->
      with {:ok, source} <- Sources.put(name, conn.body_params),
           do: send_json(conn, 202, %{source: source})
    end)
  end

  @skill %{
    intent: "Update a project source from GitHub now",
    endpoint: "POST /api/projects/sources/:name/update",
    params: %{name: @name_param},
    returns: "JSON {source}. 202: the update goes on in the background.",
    notes: "404 for an unknown source. #{@refusals}",
    category: "projects"
  }
  post "/:name/update" do
    changing(conn, fn conn ->
      with {:ok, source} <- Sources.update(name), do: send_json(conn, 202, %{source: source})
    end)
  end

  @skill %{
    intent: "Stop updating a project source, optionally deleting its clone",
    endpoint: "DELETE /api/projects/sources/:name",
    params: %{
      name: @name_param,
      delete_files: %{
        required: false,
        in: "query",
        values: ~w(true false),
        default: "false",
        doc: "Also delete the clone, with the cached index inside it"
      }
    },
    returns: "JSON {status, name, files_deleted}",
    notes: "404 for an unknown source; 409 while it is being updated or scanned. #{@refusals}",
    category: "projects"
  }
  delete "/:name" do
    changing(conn, fn conn ->
      with {:ok, delete_files?} <- flag(conn.query_params["delete_files"]),
           :ok <- Sources.remove(name, delete_files?) do
        send_json(conn, 200, %{status: "removed", name: name, files_deleted: delete_files?})
      end
    end)
  end

  match _ do
    send_json(conn, 404, %{error: "not found"})
  end

  defp managed(conn, fun) do
    if Sources.enabled?() do
      case fun.(conn) do
        %Plug.Conn{} = conn -> conn
        {:error, {kind, message}} -> send_json(conn, status(kind), %{error: message})
      end
    else
      send_json(conn, 403, %{
        error: "project sources are off on this node; GIULIA_MANAGED_PROJECTS=true turns them on"
      })
    end
  end

  defp changing(conn, fun) do
    managed(conn, fn conn ->
      cond do
        foreign_origin?(conn) -> {:error, {:forbidden, "refused: request from another site"}}
        untyped_body?(conn) -> {:error, {:media_type, "the body must be application/json"}}
        true -> fun.(conn)
      end
    end)
  end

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

  defp flag(value) when value in [nil, "false"], do: {:ok, false}
  defp flag("true"), do: {:ok, true}
  defp flag(_value), do: {:error, {:invalid, "delete_files must be true or false"}}

  defp status(:invalid), do: 422
  defp status(:not_found), do: 404
  defp status(:conflict), do: 409
  defp status(:forbidden), do: 403
  defp status(:media_type), do: 415
  defp status(:io), do: 500
end
