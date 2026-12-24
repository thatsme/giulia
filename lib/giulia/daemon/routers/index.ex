defmodule Giulia.Daemon.Routers.Index do
  @moduledoc """
  Routes for the AST index (ETS-backed project metadata).

  Forwarded from `/api/index` — paths here are relative to that prefix.
  """

  use Giulia.Daemon.SkillRouter

  # -------------------------------------------------------------------
  # GET /api/index/modules — List all indexed modules
  # -------------------------------------------------------------------
  @skill %{
    intent: "List all indexed modules in a project",
    endpoint: "GET /api/index/modules",
    params: %{path: %{required: true, in: "query", doc: "Absolute project path"}},
    returns: "JSON list of module names with count",
    category: "index"
  }
  get "/modules" do
    case resolve_and_check_ready(conn) do
      {:halt, conn} ->
        conn

      {:ok, conn, project_path} ->
        modules = Giulia.Context.Store.Query.list_modules(project_path)
        send_json(conn, 200, %{modules: modules, count: length(modules)})
    end
  end

  # -------------------------------------------------------------------
  # GET /api/index/functions — List functions (optionally filtered by module)
  # -------------------------------------------------------------------
  @skill %{
    intent: "List functions in a project or module",
    endpoint: "GET /api/index/functions",
    params: %{
      path: %{required: true, in: "query", doc: "Absolute project path"},
      module: %{required: false, in: "query", doc: "Filter to one module"}
    },
    returns: "JSON list of function signatures with arities and line numbers",
    category: "index"
  }
  get "/functions" do
    case resolve_and_check_ready(conn) do
      {:halt, conn} ->
        conn

      {:ok, conn, project_path} ->
        module_filter = conn.query_params["module"]
        functions = Giulia.Context.Store.Query.list_functions(project_path, module_filter)

        send_json(conn, 200, %{
          functions: functions,
          count: length(functions),
          module: module_filter
        })
    end
  end

  # -------------------------------------------------------------------
  # GET /api/index/module_details — Full module metadata
  # -------------------------------------------------------------------
  @skill %{
    intent:
      "Get full module details (file, moduledoc, functions, types, specs, callbacks, struct, behaviours implemented, implementers of a behaviour)",
    endpoint: "GET /api/index/module_details",
    params: %{
      path: %{required: true, in: "query", doc: "Absolute project path"},
      module: %{required: true, in: "query", doc: "Module name (e.g. Giulia.Context.Store)"}
    },
    returns: "JSON with module metadata including all API surface",
    notes:
      "`details` is text. `Behaviours:` lists the module's `@behaviour` declarations; " <>
        "`Implementers:` (on a behaviour module) lists project modules declaring `@behaviour` for it. " <>
        "Only `@behaviour` counts — `use` does not. A file's `@behaviour` lines belong to its first module.",
    category: "index"
  }
  get "/module_details" do
    case resolve_and_check_ready(conn) do
      {:halt, conn} ->
        conn

      {:ok, conn, project_path} ->
        module = conn.query_params["module"]

        if module do
          details = Giulia.Context.Store.Formatter.module_details(project_path, module)
          send_json(conn, 200, %{module: module, details: details})
        else
          send_json(conn, 400, %{error: "Missing required query param: module"})
        end
    end
  end

  # -------------------------------------------------------------------
  # GET /api/index/summary — Project shape overview
  # -------------------------------------------------------------------
  @skill %{
    intent: "Get project summary (modules, functions, types, specs count)",
    endpoint: "GET /api/index/summary",
    params: %{path: %{required: true, in: "query", doc: "Absolute project path"}},
    returns: "JSON project shape summary",
    category: "index"
  }
  get "/summary" do
    case resolve_and_check_ready(conn) do
      {:halt, conn} ->
        conn

      {:ok, conn, project_path} ->
        summary = Giulia.Context.Store.Formatter.project_summary(project_path)
        send_json(conn, 200, %{summary: summary})
    end
  end

  # -------------------------------------------------------------------
  # GET /api/index/status — Indexer status
  # -------------------------------------------------------------------
  @skill %{
    intent: "Check indexer status (scan state, file count, last scan time)",
    endpoint: "GET /api/index/status",
    params: %{path: %{required: false, in: "query", doc: "Project path for per-project status"}},
    returns: "JSON indexer status",
    notes:
      "status is scanning | building | idle | empty | failed; building = files indexed, " <>
        "knowledge graph not yet published; idle = project ready, graph published; " <>
        "empty = scan completed with zero source files (wrong path or over-aggressive " <>
        "ignore rules); failed = scan or graph build failed, reason in error. " <>
        "Also returns cache_status, merkle_root and " <>
        "compile_coverage (env, complete, missing_paths, reason: paths dev compiles that the " <>
        "MIX_ENV=test compile leaves out) and compile (status ok | failed | skipped | not_run, " <>
        "exit_code, output, at: the project's last xref compile; failed = xref call edges " <>
        "come from BEAM files of an earlier compile, if any) and freshness (stale, changed, " <>
        "added, deleted, sample, checked_at: files that differ from the index since the last " <>
        "scan; any response for a stale project also carries the x-giulia-index-stale header).",
    category: "index"
  }
  get "/status" do
    send_json(conn, 200, Giulia.Context.Indexer.status_with_cache(conn.query_params["path"]))
  end

  # -------------------------------------------------------------------
  # POST /api/index/scan — Trigger project re-index
  # -------------------------------------------------------------------
  @skill %{
    intent: "Trigger a re-index scan for a project path",
    endpoint: "POST /api/index/scan",
    params: %{
      path: %{required: true, in: "body", doc: "Absolute project path"},
      force: %{
        required: false,
        in: "body",
        default: "false",
        doc: "Bypass the L2 warm-cache and cold-extract from disk"
      }
    },
    returns:
      "JSON {status, path, force}. status \"refreshing\": the project is indexed, " <>
        "so only changed files are re-indexed in the background while the current " <>
        "index keeps answering (no 409); \"scanning\": a full scan, 409 until it " <>
        "completes. Pass `force: true` for a full scan that bypasses the L2 cache — " <>
        "needed after editing the extractor or graph builder.",
    notes:
      "422 if :path is missing, not a directory, or lacks a project marker " <>
        "(mix.exs / GIULIA.md / package.json / Cargo.toml / go.mod).",
    category: "index"
  }
  post "/scan" do
    path = conn.body_params["path"]
    force? = truthy?(conn.body_params["force"])
    resolved_path = Giulia.Core.PathMapper.resolve_path(path)

    cond do
      not is_binary(resolved_path) or resolved_path == "" ->
        send_json(conn, 422, %{
          error: "Missing or invalid :path",
          received: path
        })

      not File.dir?(resolved_path) ->
        send_json(conn, 422, %{
          error: "Path does not exist or is not a directory",
          path: resolved_path,
          received: path
        })

      not Giulia.Context.Indexer.valid_project_root?(resolved_path) ->
        # The Indexer refuses to scan directories without a project
        # marker anyway (see valid_project_root?/1). Return 422 up
        # front instead of 200 "scanning" followed by a silent cast
        # rejection.
        send_json(conn, 422, %{
          error: "No project root marker found",
          path: resolved_path,
          expected_markers: Giulia.Context.Indexer.project_markers()
        })

      true ->
        case Giulia.Context.Indexer.scan_started(resolved_path, force: force?) do
          {:error, :no_project_root} ->
            send_json(conn, 422, %{error: "No project root marker found", path: resolved_path})

          started ->
            send_json(conn, 200, %{status: started, path: resolved_path, force: force?})
        end
    end
  end

  defp truthy?(true), do: true
  defp truthy?("true"), do: true
  defp truthy?(1), do: true
  defp truthy?("1"), do: true
  defp truthy?(_), do: false

  # -------------------------------------------------------------------
  # POST /api/index/enrichment — Ingest external-tool findings
  # -------------------------------------------------------------------
  @skill %{
    intent:
      "Ingest output from external Elixir tools (Credo, Dialyzer, ...) and " <>
        "attach findings to graph vertices for consumption by intelligence " <>
        "endpoints",
    endpoint: "POST /api/index/enrichment",
    params: %{
      tool: %{required: true, in: "body", doc: "Tool name: credo, dialyzer, sobelow or coverage"},
      project: %{required: true, in: "body", doc: "Project path (must resolve to a directory)"},
      payload_path: %{required: true, in: "body", doc: "Path to the tool's output file"}
    },
    returns:
      "JSON {tool, ingested, written, replaced} — replaces all prior findings " <>
        "for this {tool, project}",
    notes:
      "payload_path must fall under the enrichment_payload_roots allowlist; 422 otherwise. " <>
        "Replace-on-ingest: prior findings for {tool, project} are deleted before the new set is written. " <>
        "409 while the project is not indexed or still being scanned or rebuilt (findings resolve to " <>
        "functions through the index): poll GET /api/index/status until idle, then ingest.",
    category: "index"
  }
  post "/enrichment" do
    tool = conn.body_params["tool"]
    project = conn.body_params["project"]
    payload_path = conn.body_params["payload_path"]

    with {:ok, project_path, payload} <-
           Giulia.Enrichment.Ingest.validate(tool, project, payload_path),
         {:ok, _} <- Giulia.Daemon.Edge.resolve_ready(%{"path" => project_path}),
         {:ok, summary} <- Giulia.Enrichment.Ingest.run(tool, project_path, payload) do
      send_json(conn, 200, summary)
    else
      {:not_ready, info} ->
        send_not_ready(conn, info)

      {:error, {:invalid_tool, _}} ->
        send_json(conn, 422, %{error: "Missing or invalid :tool"})

      {:error, {:invalid_project, received}} ->
        send_json(conn, 422, %{
          error: "Missing or invalid :project (must resolve to an existing directory)",
          received: received
        })

      {:error, {:invalid_payload_path, _}} ->
        send_json(conn, 422, %{error: "Missing or invalid :payload_path"})

      {:error, {:payload_path_not_under_root, received}} ->
        send_json(conn, 422, %{
          error: "payload_path not under any allowed root",
          allowed_roots: Giulia.Context.ScanConfig.enrichment_payload_roots(),
          received: received
        })

      {:error, {:payload_not_regular_file, received}} ->
        send_json(conn, 422, %{
          error: "payload_path is not a regular file",
          received: received
        })

      {:error, reason} ->
        send_json(conn, 422, %{error: inspect(reason)})
    end
  end

  # -------------------------------------------------------------------
  # POST /api/index/verify — Full Merkle verification
  # -------------------------------------------------------------------
  @skill %{
    intent: "Verify AST cache integrity via Merkle tree recomputation",
    endpoint: "POST /api/index/verify",
    params: %{path: %{required: true, in: "body", doc: "Absolute project path"}},
    returns: "JSON verification result (ok or corrupted)",
    category: "index"
  }
  post "/verify" do
    path = conn.body_params["path"]
    resolved_path = Giulia.Core.PathMapper.resolve_path(path)
    {:ok, report} = Giulia.Persistence.Store.verify_cache(resolved_path)
    send_json(conn, 200, report)
  end

  # -------------------------------------------------------------------
  # POST /api/index/compact — Trigger CubDB compaction (+ optional Arcade prune)
  # -------------------------------------------------------------------
  @skill %{
    intent:
      "Trigger CubDB compaction to reclaim disk space; with include=arcade " <>
        "also prune stale build_id rows from ArcadeDB (CALLS + DEPENDS_ON " <>
        "edges older than the configured retention window)",
    endpoint: "POST /api/index/compact",
    params: %{
      path: %{required: true, in: "body", doc: "Absolute project path"},
      include: %{
        required: false,
        in: "body",
        values: ["arcade"],
        doc: "Also prune stale ArcadeDB build_id rows (CALLS + DEPENDS_ON edges)"
      }
    },
    returns:
      "JSON %{status, path, arcade?: %{pruned: %{kept, pruned, keep_from, calls, depends_on}}}",
    category: "index"
  }
  post "/compact" do
    path = conn.body_params["path"]
    resolved_path = Giulia.Core.PathMapper.resolve_path(path)
    include_arcade? = conn.body_params["include"] == "arcade"

    case Giulia.Persistence.Store.compact(resolved_path) do
      :ok ->
        base = %{status: "compacting", path: resolved_path}

        body =
          if include_arcade? do
            retention = Giulia.Context.ScanConfig.arcade_history_builds()

            arcade_result =
              Giulia.Storage.Arcade.Consolidator.prune_old_builds(resolved_path, retention)

            Map.put(base, :arcade, %{retention: retention, pruned: arcade_result})
          else
            base
          end

        send_json(conn, 200, body)

      {:error, reason} ->
        send_json(conn, 500, %{error: inspect(reason)})
    end
  end

  # -------------------------------------------------------------------
  # GET /api/index/complexity — Per-function cognitive complexity ranking
  # -------------------------------------------------------------------
  @skill %{
    intent: "Rank functions by cognitive complexity (Sonar-style, nesting-aware)",
    endpoint: "GET /api/index/complexity",
    params: %{
      path: %{required: true, in: "query", doc: "Absolute project path"},
      module: %{required: false, in: "query", doc: "Filter to one module"},
      min: %{required: false, in: "query", default: "0", doc: "Minimum complexity threshold"},
      limit: %{required: false, in: "query", default: "50", doc: "Max functions returned"}
    },
    returns: "JSON list of functions sorted by complexity descending",
    category: "index"
  }
  get "/complexity" do
    case resolve_and_check_ready(conn) do
      {:halt, conn} ->
        conn

      {:ok, conn, project_path} ->
        result =
          Giulia.Context.Store.Query.functions_by_complexity(project_path,
            module: conn.query_params["module"],
            min: parse_int(conn.query_params["min"], 0),
            limit: parse_int(conn.query_params["limit"], 50)
          )

        send_json(conn, 200, result)
    end
  end

  # Temporary, see `Giulia.Compiled.Comparison`; no @skill, so that neither
  # discovery nor MCP offers it.
  get "/call_records/comparison" do
    case resolve_and_check_ready(conn) do
      {:halt, conn} ->
        conn

      {:ok, conn, project_path} ->
        opts = [
          names: conn.query_params["names"] == "true",
          dev: conn.query_params["dev"] != "false"
        ]

        case Giulia.Compiled.Comparison.run(project_path, opts) do
          {:ok, comparison} -> send_json(conn, 200, comparison)
          {:error, reason} -> send_json(conn, 404, %{error: reason})
        end
    end
  end

  match _ do
    send_json(conn, 404, %{error: "not found"})
  end

  defp parse_int(nil, default), do: default

  defp parse_int(str, default) do
    case Integer.parse(str) do
      {n, _} -> n
      :error -> default
    end
  end
end
