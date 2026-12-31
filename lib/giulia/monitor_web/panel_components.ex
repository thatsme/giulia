defmodule Giulia.MonitorWeb.PanelComponents do
  @moduledoc """
  Markup of the monitor interface panels. Each component renders the data
  `Giulia.MonitorWeb.MonitorLive` holds; none reads anything itself.
  """

  use Phoenix.Component

  alias Phoenix.LiveView.JS

  @doc """
  Page header: page menu, project choice, the node the data comes from and,
  on the right, the monitor's version and build.
  """
  attr(:page, :atom,
    required: true,
    values: [:graph, :requests, :runtime, :storage, :config, :projects]
  )

  attr(:projects, :list, required: true)
  attr(:project, :string, default: nil)
  attr(:worker, :atom, required: true)
  attr(:error, :any, default: nil)

  @spec header(map()) :: Phoenix.LiveView.Rendered.t()
  def header(assigns) do
    ~H"""
    <header class="top">
      <strong>Giulia monitor</strong>
      <nav class="menu">
        <.link navigate={page_path("/ui", @project)} class={@page == :graph && "current"}>
          Graph
        </.link>
        <.link
          navigate={page_path("/ui/requests", @project)}
          class={@page == :requests && "current"}
        >
          Requests
        </.link>
        <.link
          navigate={page_path("/ui/runtime", @project)}
          class={@page == :runtime && "current"}
        >
          Runtime
        </.link>
        <.link
          navigate={page_path("/ui/storage", @project)}
          class={@page == :storage && "current"}
        >
          Storage
        </.link>
        <.link navigate={page_path("/ui/config", @project)} class={@page == :config && "current"}>
          Config
        </.link>
        <.link
          navigate={page_path("/ui/projects", @project)}
          class={@page == :projects && "current"}
        >
          Projects
        </.link>
      </nav>
      <form id="project-form" phx-change="project">
        <select name="project">
          <option value="">— project —</option>
          <option :for={p <- @projects} value={p} selected={p == @project}>{p}</option>
        </select>
      </form>
      <span class="muted">data from {@worker}</span>
      <span :if={@error} class="error">{format_error(@error)}</span>
      <span class="version">v{Giulia.Version.version()} (build {Giulia.Version.build()})</span>
    </header>
    """
  end

  @doc "Panel A: index status and graph counts."
  attr(:status, :map, default: nil)
  attr(:loading, :boolean, default: false)

  @spec status_panel(map()) :: Phoenix.LiveView.Rendered.t()
  def status_panel(assigns) do
    ~H"""
    <section id="panel-status" class="panel status">
      <h2 phx-click={toggle("status")} title="Fold or unfold">Project status</h2>
      <p :if={!@status and @loading} class="muted">Reading…</p>
      <dl :if={@status}>
        <dt>Index</dt>
        <dd>
          <span class={index_class(@status.status[:status])}>{@status.status[:status]}</span>
          · {@status.status[:file_count]} files
        </dd>
        <dt>Last scan</dt>
        <dd>{@status.status[:last_scan] || "never"}</dd>
        <dt>Cache</dt>
        <dd>{@status.status[:cache_status]} · Merkle {@status.status[:merkle_root] || "–"}</dd>
        <dt>Freshness</dt>
        <dd>{freshness(@status.status[:freshness])}</dd>
        <dt>Compile</dt>
        <dd>{get_in(@status.status, [:compile, :status]) || "–"}</dd>
        <dt>Toolchain</dt>
        <dd>
          <span :if={mismatches(@status.status) == []}>matches the daemon</span>
          <span :for={m <- mismatches(@status.status)} class="warn">{m}</span>
        </dd>
        <dt>Graph</dt>
        <dd>{graph_counts(@status.stats)}</dd>
        <dt>Tool output</dt>
        <dd>{ingests_line(Map.get(@status, :ingests, []))}</dd>
      </dl>
      <.scan_history :if={@status} scans={Map.get(@status, :scans, [])} />
    </section>
    """
  end

  attr(:scans, :list, required: true)

  # Panel C: the newest scan on one line, the others on opening.
  defp scan_history(assigns) do
    ~H"""
    <details class="scans">
      <summary>
        Recent scans
        <span :if={@scans == []} class="muted">· none since the daemon started</span>
        <span :if={@scans != []}>· {scan_line(hd(@scans))}</span>
      </summary>
      <table :if={@scans != []}>
        <tr>
          <th>Started</th>
          <th>Kind</th>
          <th>Outcome</th>
          <th>Files</th>
          <th>Duration</th>
        </tr>
        <tr :for={s <- @scans}>
          <td>{time(s.started_at)}</td>
          <td>{s.kind}</td>
          <td class={outcome_class(s.outcome)} title={s.error}>{s.outcome}</td>
          <td>{s.files}</td>
          <td>{duration(s.duration_ms)}</td>
        </tr>
      </table>
    </details>
    """
  end

  @doc "Panel D: graph options and the canvas (owned by the `Graph` hook)."
  attr(:focus, :string, default: nil)
  attr(:depth, :integer, required: true)
  attr(:max_depth, :integer, required: true)
  attr(:exclude, :string, required: true)
  attr(:external, :boolean, required: true)
  attr(:group_depth, :integer, default: nil)
  attr(:edge_kinds, :list, default: [])
  attr(:hidden_kinds, :any, default: MapSet.new())
  attr(:min_fan_in, :integer, default: 0)
  attr(:min_fan_out, :integer, default: 0)
  attr(:max_nodes, :integer, default: nil)
  attr(:left_out, :integer, default: 0)
  attr(:modules, :list, required: true)
  attr(:error, :any, default: nil)
  attr(:preparing, :boolean, default: false)
  attr(:ready_at, :any, default: nil)
  attr(:loading, :string, default: nil)

  @spec graph_panel(map()) :: Phoenix.LiveView.Rendered.t()
  def graph_panel(assigns) do
    ~H"""
    <section id="panel-graph" class="panel graph">
      <h2 phx-click={toggle("graph")} title="Fold or unfold">Graph</h2>
      <form id="focus-form" phx-submit="focus" class="row">
        <input name="module" list="modules" value={@focus} placeholder="focus module" />
        <datalist id="modules"><option :for={m <- @modules} value={m} /></datalist>
        <button type="submit">Focus</button>
        <button type="button" phx-click="reset_graph">Reset</button>
      </form>
      <form id="graph-options" phx-change="graph_options" class="row">
        <label>
          Depth
          <select name="depth">
            <option :for={d <- 0..@max_depth} value={d} selected={d == @depth}>{d}</option>
          </select>
        </label>
        <label>
          Exclude paths <input name="exclude" value={@exclude} phx-debounce="500" />
        </label>
        <label>
          <input type="hidden" name="external" value="false" />
          <input type="checkbox" name="external" value="true" checked={@external} />
          modules outside the project
        </label>
        <label>
          Group by namespace
          <select name="group_depth">
            <option value="" selected={@group_depth == nil}>off</option>
            <option :for={d <- 1..4} value={d} selected={d == @group_depth}>{d} segments</option>
          </select>
        </label>
        <span :if={@edge_kinds != []} class="kinds">
          Edges
          <input type="hidden" name="kinds[]" value="" />
          <label :for={k <- @edge_kinds}>
            <input type="checkbox" name="kinds[]" value={k} checked={k not in @hidden_kinds} />{k}
          </label>
        </span>
        <label>
          Min fan-in
          <input type="number" name="min_fan_in" min="0" value={@min_fan_in} phx-debounce="500" />
        </label>
        <label>
          Min fan-out
          <input type="number" name="min_fan_out" min="0" value={@min_fan_out} phx-debounce="500" />
        </label>
        <label>
          Max nodes
          <input
            type="number"
            name="max_nodes"
            min="1"
            value={@max_nodes}
            placeholder="no cap"
            phx-debounce="500"
          />
        </label>
      </form>
      <p :if={@left_out > 0} class="warn">
        {@left_out} loaded modules not shown (filters or node cap).
      </p>
      <p :if={!@error and @ready_at} class="ok">
        Scan completed at {time(@ready_at)}, graph updated.
      </p>
      <p class="muted">Click: details (a group opens). Double-click: add its neighbours.</p>
      <div class="canvas-wrap">
        <div id="graph" class="canvas" phx-hook="Graph" phx-update="ignore"></div>
        <div :if={@loading} class="canvas-message">Loading the graph of {@loading}…</div>
        <div :if={!@loading && @error && @preparing} class="canvas-message warn">
          Scan completed — preparing the graph metrics…
        </div>
        <div :if={!@loading && @error && !@preparing} class={["canvas-message", message_class(@error)]}>
          {format_error(@error)}
        </div>
      </div>
    </section>
    """
  end

  @doc "Panel E: the selected module."
  attr(:details, :any, default: nil)
  attr(:unresolved, :any, default: nil)

  @spec details_panel(map()) :: Phoenix.LiveView.Rendered.t()
  def details_panel(assigns) do
    ~H"""
    <section id="panel-details" class="panel details">
      <h2 phx-click={toggle("details")} title="Fold or unfold">Module</h2>
      <p :if={@details == nil} class="muted">Click a module in the graph.</p>
      <p :if={match?({:error, _}, @details) or match?({:not_ready, _}, @details)} class="error">
        {format_error(@details)}
      </p>
      <.module_body :if={match?({:ok, _}, @details)} d={elem(@details, 1)} unresolved={@unresolved} />
    </section>
    """
  end

  attr(:d, :map, required: true)
  attr(:unresolved, :any, default: nil)

  defp module_body(assigns) do
    ~H"""
    <div>
        <h3>{@d.module}</h3>
        <dl>
          <dt>Heatmap</dt>
          <dd><span class={"zone #{@d.heatmap.zone}"}>{@d.heatmap.zone}</span> score {@d.heatmap.score}</dd>
          <dt>Breakdown</dt>
          <dd>{breakdown(@d.heatmap[:breakdown])}</dd>
          <dt>Change risk</dt>
          <dd>{change_risk(@d.change_risk)}</dd>
          <dt>Unresolved calls</dt>
          <dd>{unresolved(@unresolved, @d.heatmap[:file])}</dd>
          <dt>Runtime hot spots</dt>
          <dd>
            <span :if={@d.hot_spots == []} class="muted">none on the worker</span>
            <span :for={s <- @d.hot_spots}>
              {s[:reductions_pct]}% reductions · {s[:memory_kb]} KB · queue {s[:message_queue]}
            </span>
          </dd>
          <dt>Tool findings</dt>
          <dd>{findings_summary(@d[:findings])}</dd>
        </dl>
        <.tool_findings :if={findings_list(@d[:findings]) != []} list={findings_list(@d[:findings])} />
        <details>
          <summary>Index details</summary>
          <pre>{@d.details}</pre>
        </details>
    </div>
    """
  end

  attr(:list, :list, required: true)

  # The external-tool findings on the module and its functions, errors
  # first: what Credo, Dialyzer, Sobelow and the coverage report said.
  defp tool_findings(assigns) do
    ~H"""
    <details class="findings" open>
      <summary>Findings</summary>
      <table class="table">
        <tr>
          <th>Severity</th>
          <th>Tool</th>
          <th>Check</th>
          <th>Function</th>
          <th>Line</th>
          <th>Message</th>
        </tr>
        <tr :for={f <- @list}>
          <td class={severity_class(f[:severity])}>{f[:severity]}</td>
          <td>{f.tool}</td>
          <td>{f[:check]}</td>
          <td>{finding_target(f)}</td>
          <td>{f[:line]}</td>
          <td>{f[:message]}</td>
        </tr>
      </table>
    </details>
    """
  end

  @doc "Panel F: one analysis at a time, its modules, and the overlay."
  attr(:kinds, :list, required: true)
  attr(:kind, :atom, default: nil)
  attr(:analysis, :any, default: nil)

  @spec analysis_panel(map()) :: Phoenix.LiveView.Rendered.t()
  def analysis_panel(assigns) do
    ~H"""
    <section id="panel-analysis" class="panel analysis">
      <h2 phx-click={toggle("analysis")} title="Fold or unfold">Analysis</h2>
      <form id="analysis-form" phx-change="analysis" class="row">
        <select name="kind">
          <option value="" selected={@kind == nil}>— choose —</option>
          <option :for={k <- @kinds} value={k} selected={k == @kind} title={describe(k)}>
            {label(k)}
          </option>
        </select>
        <button :if={@kind} type="button" phx-click="clear_analysis">Clear</button>
      </form>
      <p :if={@kind} class="muted">{describe(@kind)}</p>
      <p :if={@analysis == :loading} class="muted">Computing…</p>
      <p :if={match?({:error, _}, @analysis) or match?({:not_ready, _}, @analysis)} class="error">
        {format_error(@analysis)}
      </p>
      <.analysis_body :if={match?({:ok, _}, @analysis)} a={elem(@analysis, 1)} />
    </section>
    """
  end

  attr(:a, :map, required: true)

  defp analysis_body(assigns) do
    ~H"""
    <div>
      <p>{length(@a.modules)} modules, highlighted in the graph. Click one to focus it.</p>
      <ul class="modules">
        <li :for={m <- @a.modules}>
          <a href="#" phx-click="focus" phx-value-module={m}>{m}</a>
        </li>
      </ul>
    </div>
    """
  end

  @doc """
  Panel G: the static supervision tree, folded below the top level. A
  project module in it focuses the graph.
  """
  attr(:supervision, :any, default: nil)
  attr(:modules, :list, default: [])

  @spec supervision_panel(map()) :: Phoenix.LiveView.Rendered.t()
  def supervision_panel(assigns) do
    ~H"""
    <section id="panel-supervision" class="panel supervision">
      <h2 phx-click={toggle("supervision")} title="Fold or unfold">Supervision tree</h2>
      <p :if={@supervision == :loading} class="muted">Reading…</p>
      <p
        :if={match?({:error, _}, @supervision) or match?({:not_ready, _}, @supervision)}
        class="error"
      >
        {format_error(@supervision)}
      </p>
      <.supervision_body
        :if={match?({:ok, _}, @supervision)}
        tree={elem(@supervision, 1)}
        modules={MapSet.new(@modules)}
      />
    </section>
    """
  end

  attr(:tree, :map, required: true)
  attr(:modules, :any, required: true)

  defp supervision_body(assigns) do
    assigns = assign(assigns, :strategies, Map.new(assigns.tree.edges, &{&1.from, &1.strategy}))

    ~H"""
    <div>
      <p :if={@tree.roots == []} class="muted">No supervisor found in the project's code.</p>
      <p :if={@tree.roots != []} class="muted">
        {@tree.supervisor_count} supervisors · {@tree.supervised_count} supervised processes.
        Children in start order.
      </p>
      <ul class="tree">
        <.sup_node
          :for={node <- @tree.roots}
          node={node}
          strategies={@strategies}
          modules={@modules}
          open={true}
        />
      </ul>
    </div>
    """
  end

  attr(:node, :map, required: true)
  attr(:strategies, :map, required: true)
  attr(:modules, :any, required: true)
  attr(:open, :boolean, default: false)

  defp sup_node(assigns) do
    ~H"""
    <li>
      <details :if={@node.children != []} open={@open}>
        <summary><.sup_label node={@node} strategies={@strategies} modules={@modules} /></summary>
        <ul>
          <.sup_node :for={c <- @node.children} node={c} strategies={@strategies} modules={@modules} />
        </ul>
      </details>
      <span :if={@node.children == []}>
        <.sup_label node={@node} strategies={@strategies} modules={@modules} />
      </span>
    </li>
    """
  end

  attr(:node, :map, required: true)
  attr(:strategies, :map, required: true)
  attr(:modules, :any, required: true)

  defp sup_label(assigns) do
    ~H"""
    <a :if={@node.key in @modules} href="#" phx-click="focus" phx-value-module={@node.key}>
      {@node.key}
    </a>
    <span :if={@node.key not in @modules}>{@node.key}</span>
    <span class="muted">{sup_flags(@node, @strategies)}</span>
    <span :if={@node[:children_unresolved]} class="warn" title="Some children could not be read from the source">
      children not resolved
    </span>
    """
  end

  @doc """
  Panel K: storage checks and compaction, each with its last report
  (`results`: action => `:running` or the result).
  """
  attr(:results, :map, required: true)

  @spec storage_panel(map()) :: Phoenix.LiveView.Rendered.t()
  def storage_panel(assigns) do
    ~H"""
    <section id="panel-storage" class="panel storage">
      <h2 phx-click={toggle("storage")} title="Fold or unfold">Storage</h2>
      <div :for={{key, title, help} <- storage_actions()} class="action">
        <div class="row">
          <button
            :if={key != :compact}
            type="button"
            phx-click="check"
            phx-value-check={key}
            disabled={@results[key] == :running}
          >
            {title}
          </button>
          <form :if={key == :compact} id="compact-form" phx-submit="compact" class="row">
            <button
              type="submit"
              data-confirm="Compact the L2 cache of this project? CubDB rewrites its file; no entry in use is lost."
              disabled={@results[key] == :running}
            >
              {title}
            </button>
            <label>
              <input type="checkbox" name="prune_l3" value="true" />
              also remove ArcadeDB rows of builds past the retention window
            </label>
          </form>
          <span class="muted">{help}</span>
        </div>
        <p :if={@results[key] == :running} class="muted">Running…</p>
        <.storage_result :if={@results[key] not in [nil, :running]} result={@results[key]} />
      </div>
    </section>
    """
  end

  attr(:result, :any, required: true)

  defp storage_result(assigns) do
    ~H"""
    <div>
      <p :if={match?({:ok, _}, @result)} class={verdict_class(elem(@result, 1))}>
        {verdict(elem(@result, 1))}
      </p>
      <p :if={!match?({:ok, _}, @result)} class={message_class(@result)}>
        {format_error(@result)}
      </p>
      <details :if={match?({:ok, _}, @result)}>
        <summary>Report</summary>
        <pre>{report_text(elem(@result, 1))}</pre>
      </details>
    </div>
    """
  end

  defp storage_actions do
    [
      {:cache, "Verify the L2 cache",
       "Recomputes the Merkle tree of the cached files and compares it with the stored one."},
      {:l2, "Compare L1 with L2",
       "The graph, ASTs and metrics in memory against the cache on disk: counts and a sample."},
      {:l3, "Compare L1 with L3",
       "Function call edges in memory against ArcadeDB: a sample per resolution kind."},
      {:compact, "Compact the L2 cache",
       "Rewrites the cache file without superseded entries, to reclaim disk space."}
    ]
  end

  defp verdict(%{overall: overall}), do: "Result: #{overall}"
  defp verdict(%{status: status}), do: "Result: #{status}"
  defp verdict(_report), do: "Done."

  # `overall` is an atom in some reports, a string in others.
  defp verdict_class(%{overall: overall}) do
    case to_string(overall) do
      "pass" -> "ok"
      "incomplete" -> "warn"
      _fail -> "error"
    end
  end

  defp verdict_class(%{status: status}) when status in ["ok", "compacting"], do: "ok"
  defp verdict_class(%{status: "no_cache"}), do: "warn"
  defp verdict_class(_report), do: "error"

  defp report_text(report) do
    case Jason.encode(report, pretty: true) do
      {:ok, text} -> text
      {:error, _not_json} -> inspect(report, pretty: true, limit: :infinity)
    end
  end

  @doc "Panel B: the worker's request feed, newest first."
  attr(:events, :any, required: true)
  attr(:only_project, :boolean, required: true)
  attr(:hidden, :string, required: true)

  @spec events_panel(map()) :: Phoenix.LiveView.Rendered.t()
  def events_panel(assigns) do
    ~H"""
    <section id="panel-events" class="panel events">
      <h2 phx-click={toggle("events")} title="Fold or unfold">Requests</h2>
      <form id="events-filter" phx-change="events_filter" class="row">
        <input type="hidden" name="only_project" value="false" />
        <label>
          <input type="checkbox" name="only_project" value="true" checked={@only_project} />
          this project only
        </label>
        <label>
          Hide paths <input name="hidden" value={@hidden} placeholder="/api/index/status, …" phx-debounce="500" />
        </label>
      </form>
      <ol id="events" phx-update="stream" class="feed">
        <li :for={{dom_id, e} <- @events} id={dom_id}>
          <details>
            <summary>
              <span class="muted">{time(e.at)}</span>
              <span :if={e.method}>{e.method} {e.path}</span>
              <span :if={!e.method}>{e.event}</span>
              <span :if={e.status} class={status_class(e.status)}>{e.status}</span>
              <span :if={e.duration_ms} class="muted">{e.duration_ms} ms</span>
            </summary>
            <pre :if={e.body}>{e.body}</pre>
          </details>
        </li>
      </ol>
    </section>
    """
  end

  # Each page keeps the project chosen on the other.
  defp page_path(path, nil), do: path
  defp page_path(path, project), do: path <> "?" <> URI.encode_query(%{"project" => project})

  # Folding is done in the browser; LiveView keeps the class across updates.
  defp toggle(panel), do: JS.toggle_class("collapsed", to: "#panel-" <> panel)

  # ---------------------------------------------------------------------------
  # Formatting
  # ---------------------------------------------------------------------------

  @doc "One line for each failure a panel can show."
  @spec format_error(term()) :: String.t()
  def format_error({:error, :missing_path}), do: "No project chosen."

  def format_error({:not_ready, %{state: :scan_in_progress}}),
    do: "Scan in progress — the graph appears when it completes."

  def format_error({:not_ready, %{reason: reason}}), do: "Not indexed: #{reason}"
  def format_error({:error, {:not_found, module}}), do: "#{module} is not in the graph."

  def format_error({:error, {:invalid_depth, depth}}),
    do: "Depth #{inspect(depth)} is out of range."

  def format_error({:error, {:unknown_analysis, kind}}), do: "Unknown analysis #{inspect(kind)}."

  def format_error({:error, {:worker_unreachable, reason}}),
    do: "The worker cannot be reached (#{inspect(reason)})."

  def format_error({:error, {:analysis_crashed, reason}}),
    do: "The analysis failed: #{inspect(reason)}"

  def format_error({:error, {:storage_crashed, reason}}),
    do: "The action failed: #{inspect(reason)}"

  def format_error({:error, message}) when is_binary(message), do: message
  def format_error(other), do: inspect(other)

  # Not ready is a passing state, not a failure.
  defp message_class({:not_ready, _info}), do: "warn"
  defp message_class(_error), do: "error"

  defp index_class(:idle), do: "ok"
  defp index_class(status) when status in [:scanning, :building], do: "warn"
  defp index_class(_status), do: "error"

  defp freshness(nil), do: "–"

  defp freshness(f) do
    base = if f[:stale] in [nil, 0], do: "current", else: "#{f[:stale]} files behind"
    if f[:refreshing], do: base <> " · refreshing", else: base
  end

  defp mismatches(status), do: get_in(status, [:toolchain, :mismatches]) || []

  defp ingests_line([]), do: "none ingested"
  defp ingests_line(ingests), do: Enum.map_join(ingests, " · ", &ingest_text/1)

  defp ingest_text(%{tool: tool, findings: nil}), do: "#{tool}"

  defp ingest_text(%{tool: tool, findings: count, run_at: at}),
    do: "#{tool} #{count} (#{Calendar.strftime(at, "%d %b %H:%M")} UTC)"

  defp findings_summary(nil), do: "–"
  defp findings_summary(%{tools: []}), do: "no tool output ingested for this project"

  defp findings_summary(%{tools: tools, list: []}),
    do: "none from #{Enum.join(tools, ", ")}"

  defp findings_summary(%{list: list}) do
    list
    |> Enum.frequencies_by(& &1[:severity])
    |> then(fn counts -> for s <- [:error, :warning, :info], counts[s], do: "#{counts[s]} #{s}" end)
    |> Enum.join(" · ")
  end

  defp findings_list(%{list: list}), do: list
  defp findings_list(_findings), do: []

  defp finding_target(%{function: function, arity: arity}), do: "#{function}/#{arity}"
  defp finding_target(_module_scope), do: "module"

  defp severity_class(:error), do: "error"
  defp severity_class(:warning), do: "warn"
  defp severity_class(_info), do: "muted"

  defp graph_counts(nil), do: "–"

  defp graph_counts(stats),
    do: "#{stats[:vertices]} vertices · #{stats[:edges]} edges · #{stats[:components]} components"

  defp breakdown(nil), do: "–"
  defp breakdown(b), do: Enum.map_join(b, " · ", fn {k, v} -> "#{k} #{v}" end)

  defp change_risk(nil), do: "not among the ranked modules"
  defp change_risk(risk), do: "score #{risk.score} · #{breakdown(risk[:breakdown])}"

  defp unresolved(:loading, _file), do: "computing…"
  defp unresolved(nil, _file), do: "–"
  defp unresolved({:ok, by_file}, file), do: unresolved_count(Map.get(by_file, file, []))
  defp unresolved(error, _file), do: format_error(error)

  defp unresolved_count([]), do: "none"

  defp unresolved_count(findings),
    do: Enum.map_join(findings, "; ", fn f -> "#{f.call} line #{f.line}: #{f.reason}" end)

  defp label(:cycles), do: "Dependency cycles"
  defp label(:god_modules), do: "God modules"
  defp label(:facades), do: "Facades (pass-through modules)"
  defp label(:dead_code), do: "Dead code"
  defp label(:unprotected_hubs), do: "Unprotected hubs"
  defp label(:otp_risks), do: "OTP process risks"
  defp label(:single_impl), do: "Behaviours with one implementer"
  defp label(:isolated_complexity), do: "Isolated complexity"
  defp label(:orphan_specs), do: "Orphan specs"
  defp label(:duplicates), do: "Duplicate logic"
  defp label(:undefined_calls), do: "Unresolved calls"

  defp describe(:cycles),
    do: "Modules that depend on each other in a circle (A → B → … → A): none can change alone."

  defp describe(:god_modules),
    do: "Large, complex modules that many others depend on (complexity × dependents × size)."

  defp describe(:facades),
    do:
      "Thin modules that only forward calls to 3 or more others, with almost no logic of their own."

  defp describe(:dead_code),
    do: "Modules with functions nothing calls (callbacks and entry points are not counted)."

  defp describe(:unprotected_hubs),
    do:
      "Modules at least 3 others depend on, with @spec or @doc on under half of their public functions."

  defp describe(:otp_risks),
    do:
      "Process design risks: blocking init/1, handle_info without a catch-all, " <>
        "call cycles between processes, :infinity timeouts, and similar."

  defp describe(:single_impl),
    do:
      "Behaviours defined in the project with exactly one implementation: an abstraction that may not pay off."

  defp describe(:isolated_complexity),
    do: "Complex modules (complexity 10 or more) that at most one module uses."

  defp describe(:orphan_specs), do: "Modules with a @spec for a function that does not exist."

  defp describe(:duplicates),
    do: "Modules with functions nearly identical in meaning to another (embedding similarity)."

  defp describe(:undefined_calls),
    do: "Modules calling a function that does not exist (wrong name or arity, removed function)."

  defp scan_line(s),
    do:
      "#{s.kind} at #{time(s.started_at)}, #{s.outcome}, #{s.files} files, #{duration(s.duration_ms)}"

  defp outcome_class(outcome) when outcome in ["ok", "unchanged"], do: "ok"
  defp outcome_class("empty"), do: "warn"
  defp outcome_class(_outcome), do: "error"

  defp duration(nil), do: "–"
  defp duration(ms) when ms < 1000, do: "#{ms} ms"
  defp duration(ms), do: "#{Float.round(ms / 1000, 1)} s"

  defp sup_flags(node, strategies) do
    [
      strategies[node.key],
      node[:dynamic] && "dynamic",
      node[:restart] && node.restart != :permanent && to_string(node.restart),
      node[:conditional] && "conditional",
      node[:cycle] && "cycle"
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" · ")
  end

  defp time(%DateTime{} = at), do: Calendar.strftime(at, "%H:%M:%S")
  defp time(_other), do: ""

  defp status_class(status) when status >= 500, do: "error"
  defp status_class(status) when status >= 400, do: "warn"
  defp status_class(_status), do: "ok"
end
