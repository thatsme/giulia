defmodule Giulia.Daemon.Routers.Projects do
  @moduledoc """
  Routes of the project sources: the GitHub repositories the worker clones,
  updates and scans itself (`Giulia.Projects.Sources`).

  Forwarded from `/api/projects/sources` — paths here are relative to that
  prefix. Every route answers 403 unless `GIULIA_MANAGED_PROJECTS=true`.
  """

  use Giulia.Daemon.SkillRouter

  import Giulia.Daemon.ProjectRequests

  alias Giulia.Projects.Sources

  @name_param %{required: true, in: "path", doc: "Folder name under the projects root"}
  @refusals "403 when GIULIA_MANAGED_PROJECTS is not true, or for a foreign Origin or an unknown Host; " <>
              "415 for a body that is not JSON."

  @skill %{
    intent: "List the project sources: GitHub repositories cloned and kept up to date",
    endpoint: "GET /api/projects/sources",
    params: %{},
    returns:
      "JSON {sources: [{name, url, branch, followed_branch, credential, paused, path, state, commit, " <>
        "analysable, last_update, next_update, error}], count}. state: waiting, cloning, updating, scanning, " <>
        "up_to_date, access_refused, failed or paused.",
    notes: "403 when GIULIA_MANAGED_PROJECTS is not true.",
    category: "projects"
  }
  get "/" do
    answer(conn, fn conn ->
      with {:ok, sources} <- Sources.list(),
           do: send_json(conn, 200, %{sources: sources, count: length(sources)})
    end)
  end

  @skill %{
    intent: "Save the list of project sources, to load it on another daemon",
    endpoint: "GET /api/projects/sources/save",
    params: %{},
    returns:
      "JSON {sources: [{name, url, branch, credential, paused}]}. credential is a token's name.",
    notes: "Tokens are never included. 403 when GIULIA_MANAGED_PROJECTS is not true.",
    category: "projects"
  }
  get "/save" do
    answer(conn, fn conn ->
      with {:ok, sources} <- Sources.list(), do: send_json(conn, 200, Sources.saved(sources))
    end)
  end

  @skill %{
    intent: "Load a saved list of project sources, adding those not listed yet",
    endpoint: "POST /api/projects/sources/load",
    params: %{
      sources: %{required: true, in: "body", doc: "The list, as saved"},
      dry_run: %{
        required: false,
        in: "query",
        values: ~w(true false),
        default: "false",
        doc: "Only report what would be added"
      }
    },
    returns:
      "JSON {added: [name], skipped: [name], refused: [{name, error}], missing_tokens: [name]}. " <>
        "202: the clones and scans go on in the background; 200 for a dry run.",
    notes:
      "A listed name is skipped, never changed. 422 for a body that is no list. #{@refusals}",
    category: "projects"
  }
  post "/load" do
    changing(conn, fn conn ->
      with {:ok, dry_run?} <- flag(conn, "dry_run"),
           {:ok, report} <- Sources.load(conn.body_params, dry_run?),
           do: send_json(conn, if(dry_run?, do: 200, else: 202), report)
    end)
  end

  @skill %{
    intent: "Add a GitHub repository as a project, or change its address, branch or token",
    endpoint: "PUT /api/projects/sources/:name",
    params: %{
      name: @name_param,
      url: %{required: true, in: "body", doc: "https://github.com/<owner>/<repository>"},
      branch: %{required: false, in: "body", doc: "Branch; the default branch when absent"},
      credential: %{
        required: false,
        in: "body",
        doc: "Name of a stored token, for a private repository"
      }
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
    notes: "404 for an unknown source; 409 for a paused one. #{@refusals}",
    category: "projects"
  }
  post "/:name/update" do
    changing(conn, fn conn ->
      with {:ok, source} <- Sources.update(name), do: send_json(conn, 202, %{source: source})
    end)
  end

  @skill %{
    intent: "Pause a project source: delete its files and index, keep its definition",
    endpoint: "POST /api/projects/sources/:name/pause",
    params: %{name: @name_param},
    returns: "JSON {source}, its state paused",
    notes: "404 for an unknown source; 409 while it is being updated or scanned. #{@refusals}",
    category: "projects"
  }
  post "/:name/pause" do
    changing(conn, fn conn ->
      with {:ok, source} <- Sources.pause(name), do: send_json(conn, 200, %{source: source})
    end)
  end

  @skill %{
    intent: "Resume a paused project source: clone and scan it again",
    endpoint: "POST /api/projects/sources/:name/resume",
    params: %{name: @name_param},
    returns: "JSON {source}. 202: the clone and the scan go on in the background.",
    notes: "404 for an unknown source. #{@refusals}",
    category: "projects"
  }
  post "/:name/resume" do
    changing(conn, fn conn ->
      with {:ok, source} <- Sources.resume(name), do: send_json(conn, 202, %{source: source})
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
        doc: "Also delete the clone, its index and its compiled files"
      }
    },
    returns: "JSON {status, name, files_deleted}",
    notes: "404 for an unknown source; 409 while it is being updated or scanned. #{@refusals}",
    category: "projects"
  }
  delete "/:name" do
    changing(conn, fn conn ->
      with {:ok, delete_files?} <- flag(conn, "delete_files"),
           :ok <- Sources.remove(name, delete_files?) do
        send_json(conn, 200, %{status: "removed", name: name, files_deleted: delete_files?})
      end
    end)
  end

  match _ do
    send_json(conn, 404, %{error: "not found"})
  end

  defp flag(conn, name) do
    case conn.query_params[name] do
      value when value in [nil, "false"] -> {:ok, false}
      "true" -> {:ok, true}
      _ -> {:error, {:invalid, "#{name} must be true or false"}}
    end
  end
end
