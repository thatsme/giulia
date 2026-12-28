defmodule Giulia.Daemon.Routers.Intelligence do
  @moduledoc """
  Routes for intelligence features: briefing, preflight, architect brief, plan validation.

  Forwarded from multiple prefixes due to inconsistent original paths:
  - `/api/intelligence` → GET /briefing
  - `/api/briefing`     → POST /preflight
  - `/api/brief`        → GET /architect
  - `/api/plan`         → POST /validate
  """

  use Giulia.Daemon.SkillRouter

  # -------------------------------------------------------------------
  # GET /api/intelligence/briefing — Surgical Briefing (Layer 1+2)
  # -------------------------------------------------------------------
  @skill %{
    intent: "Build a surgical briefing for a prompt (semantic + graph pre-processing)",
    endpoint: "GET /api/intelligence/briefing",
    params: %{
      path: %{required: true, in: "query", doc: "Absolute project path"},
      prompt: %{
        required: true,
        in: "query",
        doc: "Task prompt to build a briefing for (alias: q)"
      }
    },
    returns: "JSON briefing with relevant modules and context",
    category: "intelligence"
  }
  get "/briefing" do
    concept = conn.query_params["prompt"] || conn.query_params["q"]

    if concept do
      case resolve_and_check_ready(conn) do
        {:halt, conn} ->
          conn

        {:ok, conn, project_path} ->
          case Giulia.Intelligence.SurgicalBriefing.build(concept, project_path) do
            {:ok, briefing} ->
              send_json(conn, 200, %{status: "ok", briefing: briefing})

            :skip ->
              send_json(conn, 200, %{
                status: "skipped",
                briefing: nil,
                message:
                  "Briefing skipped (unavailable, no embeddings, or below relevance threshold)"
              })
          end
      end
    else
      send_json(conn, 400, %{error: "Missing required query param: prompt (or q)"})
    end
  end

  # -------------------------------------------------------------------
  # POST /api/briefing/preflight — Preflight Contract Checklist (Layer 3)
  # -------------------------------------------------------------------
  @skill %{
    intent: "Run preflight contract checklist for a prompt",
    endpoint: "POST /api/briefing/preflight",
    params: %{
      prompt: %{required: true, in: "body", doc: "Task prompt"},
      path: %{required: true, in: "body", doc: "Absolute project path"},
      top_k: %{required: false, in: "body", default: "5", doc: "Modules to analyze"},
      depth: %{required: false, in: "body", default: "2", doc: "Graph traversal depth"}
    },
    returns: "JSON structured contract analysis with 6 sections per module",
    notes: "422 if the contract analysis fails for the resolved path.",
    category: "intelligence"
  }
  post "/preflight" do
    prompt = conn.body_params["prompt"]
    path = conn.body_params["path"]

    if prompt && path do
      resolved_path = Giulia.Core.PathMapper.resolve_path(path)
      top_k = parse_int_param(conn.body_params["top_k"], 5)
      depth = parse_int_param(conn.body_params["depth"], 2)

      case Giulia.Intelligence.Preflight.run(prompt, resolved_path, top_k: top_k, depth: depth) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, reason} -> send_json(conn, 422, %{error: inspect(reason)})
      end
    else
      send_json(conn, 400, %{error: "Missing required fields: prompt and path"})
    end
  end

  # -------------------------------------------------------------------
  # GET /api/brief/architect — Architect Brief (Build 91)
  # -------------------------------------------------------------------
  @skill %{
    intent: "Single-call project briefing (topology, health, constitution)",
    endpoint: "GET /api/brief/architect",
    params: %{path: %{required: true, in: "query", doc: "Absolute project path"}},
    returns:
      "JSON architect brief with project shape, heatmap, known vulnerabilities in one line, " <>
        "and constitution summary",
    category: "intelligence"
  }
  get "/architect" do
    case resolve_and_check_ready(conn) do
      {:halt, conn} ->
        conn

      {:ok, conn, project_path} ->
        case Giulia.Intelligence.ArchitectBrief.build(project_path) do
          {:ok, brief} -> send_json(conn, 200, brief)
          {:error, reason} -> send_json(conn, 500, %{error: inspect(reason)})
        end
    end
  end

  # -------------------------------------------------------------------
  # POST /api/plan/validate — Plan Validation Gate (Build 93)
  # -------------------------------------------------------------------
  @skill %{
    intent: "Validate a proposed plan against the Knowledge Graph",
    endpoint: "POST /api/plan/validate",
    params: %{
      path: %{required: true, in: "body", doc: "Absolute project path"},
      plan: %{
        required: true,
        in: "body",
        doc:
          "Plan map: modules_touched (module names) and actions (maps; create/add_dependency " <>
            "entries with module and depends_on add proposed edges)"
      }
    },
    returns: "JSON validation result with risk assessment",
    category: "intelligence"
  }
  post "/validate" do
    path = conn.body_params["path"]
    plan = conn.body_params["plan"]

    if path && plan do
      resolved_path = Giulia.Core.PathMapper.resolve_path(path)

      case Giulia.Intelligence.PlanValidator.validate(plan, resolved_path) do
        {:ok, result} -> send_json(conn, 200, result)
        {:error, message} -> send_json(conn, 400, %{error: message})
      end
    else
      send_json(conn, 400, %{error: "Missing required fields: path and plan"})
    end
  end

  # -------------------------------------------------------------------
  # GET /api/intelligence/report_rules — Report generation rules
  # -------------------------------------------------------------------
  @skill %{
    intent:
      "Get canonical report generation rules (section order, scoring formulas, idiom rules)",
    endpoint: "GET /api/intelligence/report_rules",
    params: %{},
    returns:
      "Markdown text of REPORT_RULES.md — the mandatory procedure for generating analysis reports",
    category: "intelligence"
  }
  get "/report_rules" do
    send_json(conn, 200, %{rules: Giulia.Intelligence.ReportRules.bundled(), format: "markdown"})
  end

  # -------------------------------------------------------------------
  # GET /api/intelligence/enrichments — External-tool findings for an MFA
  # -------------------------------------------------------------------
  @skill %{
    intent:
      "Return all external-tool enrichment findings (Credo, Dialyzer, ...) " <>
        "attached to a specific function MFA or module — uncapped drill-down " <>
        "for explicit agent queries",
    endpoint: "GET /api/intelligence/enrichments",
    params: %{
      path: %{required: true, in: "query", doc: "Absolute project path"},
      mfa: %{
        required: false,
        in: "query",
        format: "Module.func/arity",
        doc: "Target MFA (provide mfa OR module)"
      },
      module: %{required: false, in: "query", doc: "Target module (provide mfa OR module)"},
      include_functions: %{
        required: false,
        in: "query",
        doc:
          "With module: also the findings on the module's own functions " <>
            "(not those of nested modules). Default false"
      }
    },
    returns:
      "JSON %{findings: %{tool => [findings]}, target: \"Mod.fn/N\" | \"Mod\"} — " <>
        "empty map when no tool ingested for project; tool key with empty list " <>
        "when ingested but no findings on this target",
    notes:
      "Provide exactly one of :mfa or :module — 400 otherwise. Which tools were " <>
        "ingested, when and with how many findings per check: `enrichments` in " <>
        "GET /api/index/status.",
    category: "intelligence"
  }
  get "/enrichments" do
    case resolve_and_check_ready(conn) do
      {:halt, conn} ->
        conn

      {:ok, conn, project_path} ->
        mfa = conn.query_params["mfa"]
        module = conn.query_params["module"]

        cond do
          is_binary(mfa) and mfa != "" ->
            findings = Giulia.Enrichment.Reader.fetch_for_mfa(project_path, mfa)
            send_json(conn, 200, %{findings: findings, target: mfa})

          is_binary(module) and module != "" and conn.query_params["include_functions"] == "true" ->
            findings =
              Giulia.Enrichment.Reader.fetch_for_module_and_functions(project_path, module)

            send_json(conn, 200, %{findings: findings, target: module})

          is_binary(module) and module != "" ->
            findings = Giulia.Enrichment.Reader.fetch_for_module(project_path, module)
            send_json(conn, 200, %{findings: findings, target: module})

          true ->
            send_json(conn, 400, %{error: "Provide either :mfa or :module query param"})
        end
    end
  end

  match _ do
    send_json(conn, 404, %{error: "not found"})
  end
end
