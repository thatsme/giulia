defmodule Giulia.Daemon.Routers.Discovery do
  @moduledoc """
  Self-describing API discovery router.

  Aggregates `__skills__/0` from all domain sub-routers at request time,
  providing a single entry point for clients to discover available endpoints.

  Build 98: Discovery Engine — activates the @skill decorator pattern at runtime.
  """

  use Giulia.Daemon.SkillRouter

  @routers [
    __MODULE__,
    Giulia.Daemon.Routers.Approval,
    Giulia.Daemon.Routers.Transaction,
    Giulia.Daemon.Routers.Index,
    Giulia.Daemon.Routers.Search,
    Giulia.Daemon.Routers.Intelligence,
    Giulia.Daemon.Routers.Runtime,
    Giulia.Daemon.Routers.Knowledge,
    Giulia.Daemon.Routers.Monitor
  ]

  # -------------------------------------------------------------------
  # GET /api/discovery/skills — All skills, optional ?category=X filter
  # -------------------------------------------------------------------
  @skill %{
    intent: "List all available API skills with optional category filter",
    endpoint: "GET /api/discovery/skills",
    params: %{category: %{required: false, in: "query", doc: "Filter by category name"}},
    returns: "JSON list of skill maps (intent, endpoint, params, returns, category)",
    category: "discovery"
  }
  get "/skills" do
    skills = all_skills()

    filtered =
      case conn.query_params["category"] do
        nil -> skills
        cat -> Enum.filter(skills, &(&1.category == cat))
      end

    send_json(conn, 200, %{skills: filtered, count: length(filtered)})
  end

  # -------------------------------------------------------------------
  # GET /api/discovery/categories — Category names with counts
  # -------------------------------------------------------------------
  @skill %{
    intent: "List all skill categories with endpoint counts",
    endpoint: "GET /api/discovery/categories",
    params: %{},
    returns: "JSON list of {category, count} objects",
    category: "discovery"
  }
  get "/categories" do
    categories =
      all_skills()
      |> Enum.group_by(& &1.category)
      |> Enum.map(fn {cat, skills} -> %{category: cat, count: length(skills)} end)
      |> Enum.sort_by(& &1.category)

    send_json(conn, 200, %{categories: categories, total: length(categories)})
  end

  # -------------------------------------------------------------------
  # GET /api/discovery/search?q=TEXT — Case-insensitive intent search
  # -------------------------------------------------------------------
  @skill %{
    intent: "Search skills by keyword in intent description",
    endpoint: "GET /api/discovery/search",
    params: %{
      q: %{
        required: true,
        in: "query",
        doc: "Search text (case-insensitive substring match on intent)"
      }
    },
    returns: "JSON list of matching skill maps",
    category: "discovery"
  }
  get "/search" do
    case conn.query_params["q"] do
      nil ->
        send_json(conn, 400, %{error: "Missing required query parameter: q"})

      q ->
        q_lower = String.downcase(q)

        matches =
          Enum.filter(all_skills(), fn skill ->
            String.contains?(String.downcase(skill.intent), q_lower)
          end)

        send_json(conn, 200, %{skills: matches, count: length(matches), query: q})
    end
  end

  # -------------------------------------------------------------------
  # GET /api/discovery/report_rules — Report generation rules location + content
  # -------------------------------------------------------------------
  @skill %{
    intent: "Get REPORT_RULES.md path and content for analysis report generation",
    endpoint: "GET /api/discovery/report_rules",
    params: %{
      path: %{
        required: false,
        in: "query",
        doc: "Project path; its docs/REPORT_RULES.md is used when it has one"
      }
    },
    returns:
      "JSON with host_path (for the client to read), local_path and content (full rules text)",
    category: "discovery"
  }
  get "/report_rules" do
    alias Giulia.Intelligence.ReportRules

    project_path = resolve_project_path(conn)

    send_json(conn, 200, %{
      host_path: ReportRules.host_path(),
      local_path: ReportRules.local_path(project_path),
      content: ReportRules.content(project_path),
      hint: "host_path uses ~ (client resolves). Content included as fallback."
    })
  end

  # -------------------------------------------------------------------
  # GET /api/discovery/docs — Client documents embedded in this build
  # -------------------------------------------------------------------
  @skill %{
    intent:
      "Get the client documentation (SKILL.md, REPORT_RULES.md) of the running build, or check whether a local copy is current",
    endpoint: "GET /api/discovery/docs",
    params: %{
      name: %{
        required: false,
        in: "query",
        doc: "Document: skill or report_rules. Omit to list the documents with their hashes"
      },
      sha256: %{
        required: false,
        in: "query",
        doc:
          "SHA-256 (hex) of the local copy; the answer then says current true/false and includes the text only when stale"
      }
    },
    returns:
      "Without name: {docs: [{name, sha256, bytes, build}], build}. With name: {name, sha256, bytes, build, content} plus current when sha256 is given",
    category: "discovery"
  }
  get "/docs" do
    alias Giulia.Intelligence.BundledDocs

    case conn.query_params["name"] do
      name when name in [nil, ""] ->
        send_json(conn, 200, %{docs: BundledDocs.list(), build: Giulia.Version.build()})

      name ->
        case BundledDocs.fetch(name, conn.query_params["sha256"]) do
          {:ok, doc} ->
            send_json(conn, 200, doc)

          {:error, :unknown_doc} ->
            send_json(conn, 404, %{
              error: "unknown document: #{name}",
              available: BundledDocs.names()
            })
        end
    end
  end

  match _ do
    send_json(conn, 404, %{error: "not found"})
  end

  # -------------------------------------------------------------------
  # Private
  # -------------------------------------------------------------------
  defp all_skills do
    Enum.flat_map(@routers, & &1.__skills__())
  end
end
