defmodule Giulia.MonitorWeb.RuntimeComponents do
  @moduledoc """
  Markup of the runtime page panels (`Giulia.MonitorWeb.RuntimeLive`):
  BEAM health (H), burst profiles (I), connection and observation (J).
  Each renders the data the page holds; none reads anything itself.
  """

  use Phoenix.Component

  alias Phoenix.LiveView.JS

  @doc "Panel H: pulse, alerts, trends and top processes of the worker."
  attr(:runtime, :any, required: true)
  attr(:metric, :atom, required: true)
  attr(:worker, :atom, required: true)

  @spec health_panel(map()) :: Phoenix.LiveView.Rendered.t()
  def health_panel(assigns) do
    ~H"""
    <section id="panel-health" class="panel health">
      <h2 phx-click={toggle("health")} title="Fold or unfold">Runtime of {@worker}</h2>
      <p :if={@runtime == nil} class="muted">Reading…</p>
      <p :if={match?({:error, _}, @runtime)} class="error">{format_error(@runtime)}</p>
      <.health_body :if={is_map(@runtime)} r={@runtime} metric={@metric} />
    </section>
    """
  end

  attr(:r, :map, required: true)
  attr(:metric, :atom, required: true)

  defp health_body(assigns) do
    ~H"""
    <div>
      <p :if={match?({:error, _}, @r.pulse)} class="error">
        Pulse unavailable: {inspect(elem(@r.pulse, 1))}
      </p>
      <dl :if={match?({:ok, _}, @r.pulse)} class="pulse">
        <dt>Memory</dt>
        <dd>{beam(@r.pulse, :memory_mb)} MB</dd>
        <dt>Processes</dt>
        <dd>{beam(@r.pulse, :processes)}</dd>
        <dt>Run queue</dt>
        <dd>{beam(@r.pulse, :run_queue)} · {beam(@r.pulse, :schedulers)} schedulers</dd>
        <dt>ETS</dt>
        <dd>{ets(@r.pulse)}</dd>
        <dt>Uptime</dt>
        <dd>{uptime(beam(@r.pulse, :uptime_seconds))}</dd>
        <dt>Warnings</dt>
        <dd>
          <span :if={warnings(@r.pulse) == []} class="ok">none</span>
          <span :for={w <- warnings(@r.pulse)} class="warn">{w}</span>
        </dd>
      </dl>
      <h3>Alerts</h3>
      <p :if={@r.alerts == []} class="ok">No alert.</p>
      <ul :if={@r.alerts != []}>
        <li :for={a <- @r.alerts} class="warn">{alert(a)}</li>
      </ul>
      <h3>Trend (last 20 samples)</h3>
      <div class="trends">
        <.trend label="Memory (MB)" points={@r.trends.memory} />
        <.trend label="Processes" points={@r.trends.processes} />
        <.trend label="Run queue" points={@r.trends.run_queue} />
      </div>
      <h3>Top processes</h3>
      <form id="metric-form" phx-change="metric" class="row">
        <label>
          by
          <select name="metric">
            <option value="reductions" selected={@metric == :reductions}>reductions</option>
            <option value="memory" selected={@metric == :memory}>memory</option>
            <option value="message_queue" selected={@metric == :message_queue}>
              message queue
            </option>
          </select>
        </label>
      </form>
      <p :if={match?({:error, _}, @r.top)} class="error">
        Unavailable: {inspect(elem(@r.top, 1))}
      </p>
      <table :if={match?({:ok, _}, @r.top)} class="table">
        <tr>
          <th>Process</th>
          <th>Current function</th>
          <th>Reductions</th>
          <th>Memory (KB)</th>
          <th>Queue</th>
        </tr>
        <tr :for={p <- elem(@r.top, 1)}>
          <td>{p.module || p.pid}</td>
          <td class="muted">{p.current_function}</td>
          <td>{p.reductions}</td>
          <td>{p.memory_kb}</td>
          <td class={p.message_queue > 0 && "warn"}>{p.message_queue}</td>
        </tr>
      </table>
    </div>
    """
  end

  attr(:label, :string, required: true)
  attr(:points, :list, required: true)

  # A sparkline of the numeric values, with the last value.
  defp trend(assigns) do
    assigns = assign(assigns, :values, for(%{value: v} <- assigns.points, is_number(v), do: v))

    ~H"""
    <figure class="trend">
      <figcaption>
        {@label}: <strong>{List.last(@values) || "–"}</strong>
      </figcaption>
      <svg
        :if={length(@values) > 1}
        viewBox="0 0 200 40"
        preserveAspectRatio="none"
        role="img"
        aria-label={@label}
      >
        <polyline points={polyline(@values)} />
      </svg>
      <span :if={length(@values) < 2} class="muted">collecting…</span>
    </figure>
    """
  end

  @doc "Panel I: burst profiles, newest first; one opens on a click."
  attr(:runtime, :any, required: true)
  attr(:profile, :string, default: nil)

  @spec profiles_panel(map()) :: Phoenix.LiveView.Rendered.t()
  def profiles_panel(assigns) do
    ~H"""
    <section id="panel-profiles" class="panel profiles">
      <h2 phx-click={toggle("profiles")} title="Fold or unfold">Burst profiles</h2>
      <p class="muted">
        Recorded by the monitor when the worker's activity spikes: peak usage
        and the modules that ran hottest during the burst.
      </p>
      <p :if={is_map(@runtime) and @runtime.profiles == []} class="muted">
        No burst recorded{not_running(@runtime)}.
      </p>
      <ul :if={is_map(@runtime)} class="modules">
        <li :for={p <- @runtime.profiles}>
          <a href="#" phx-click="profile" phx-value-id={p.id}>
            {p[:timestamp] || p.id} · {p[:duration_ms]} ms · {p[:snapshot_count]} samples
          </a>
          <.profile_body :if={p.id == @profile} p={p} />
        </li>
      </ul>
    </section>
    """
  end

  attr(:p, :map, required: true)

  defp profile_body(assigns) do
    ~H"""
    <div class="profile">
      <p :if={@p[:peak]}>
        Peak: {@p.peak[:memory_mb]} MB (+{@p.peak[:memory_delta_mb]} MB),
        {@p.peak[:process_count]} processes, run queue {@p.peak[:run_queue]}
      </p>
      <ul :if={@p[:bottleneck_analysis]}>
        <li :for={line <- List.wrap(@p.bottleneck_analysis)}>{line}</li>
      </ul>
      <table :if={@p[:hot_modules] not in [nil, []]} class="table">
        <tr>
          <th>Module</th>
          <th>CPU %</th>
          <th>Memory (MB)</th>
          <th>Samples</th>
        </tr>
        <tr :for={m <- @p.hot_modules}>
          <td>{m.module}</td>
          <td>{m[:reductions_pct]}</td>
          <td>{m[:memory_mb]}</td>
          <td>{m[:sample_count]}</td>
        </tr>
      </table>
    </div>
    """
  end

  @doc """
  Panel J: the monitor's link to the worker and observation sessions: the
  samples of the running observation and the finished ones, one opening
  its profile on a click.
  """
  attr(:runtime, :any, required: true)
  attr(:observe, :any, default: nil)
  attr(:observation, :string, default: nil)

  @spec connection_panel(map()) :: Phoenix.LiveView.Rendered.t()
  def connection_panel(assigns) do
    ~H"""
    <section id="panel-connection" class="panel connection">
      <h2 phx-click={toggle("connection")} title="Fold or unfold">Connection and observation</h2>
      <dl :if={is_map(@runtime)}>
        <dt>Monitor</dt>
        <dd>{monitor_line(@runtime.monitor)}</dd>
        <dt>Observation</dt>
        <dd>{observation_line(@runtime.observation)}</dd>
      </dl>
      <p class="muted">
        An observation samples another BEAM node (same cookie, long names) at
        an interval and sends the samples to the worker until it is stopped.
      </p>
      <form
        :if={!observing?(@runtime)}
        id="observe-form"
        phx-submit="observe_start"
        class="row"
      >
        <input name="node" placeholder="app@host" />
        <input name="cookie" type="password" placeholder="cookie (optional)" autocomplete="off" />
        <label>
          every <input name="interval_ms" type="number" min="100" value="5000" /> ms
        </label>
        <button type="submit">Start observing</button>
      </form>
      <button :if={observing?(@runtime)} type="button" phx-click="observe_stop">
        Stop observing
      </button>
      <p :if={@observe == :working} class="muted">Working…</p>
      <p :if={match?({:ok, _}, @observe)} class="ok">{observe_result(@observe)}</p>
      <p :if={match?({:error, _}, @observe)} class="error">{observe_result(@observe)}</p>
      <.observed
        :if={observing?(@runtime) and @runtime.samples != []}
        node={@runtime.observation.node}
        samples={@runtime.samples}
      />
      <.finished :if={is_map(@runtime)} observations={@runtime.observations} open={@observation} />
    </section>
    """
  end

  attr(:node, :string, required: true)
  attr(:samples, :list, required: true)

  # The latest sample of the running observation, its trend and its
  # hottest processes.
  defp observed(assigns) do
    assigns = assign(assigns, :m, List.last(assigns.samples).metrics)

    ~H"""
    <div class="observed">
      <h3>{@node}</h3>
      <dl class="pulse">
        <dt>Memory</dt>
        <dd>{@m.memory_mb} MB</dd>
        <dt>Processes</dt>
        <dd>{@m.process_count}</dd>
        <dt>Run queue</dt>
        <dd>{@m.run_queue} · {@m.schedulers_online} schedulers</dd>
        <dt>Reductions/s</dt>
        <dd>{@m.reductions_per_sec}</dd>
        <dt>ETS</dt>
        <dd>{@m.ets_tables} tables</dd>
      </dl>
      <h3>Trend (last {length(@samples)} samples)</h3>
      <div class="trends">
        <.trend label="Memory (MB)" points={points(@samples, :memory_mb)} />
        <.trend label="Processes" points={points(@samples, :process_count)} />
        <.trend label="Reductions/s" points={points(@samples, :reductions_per_sec)} />
      </div>
      <h3>Top processes</h3>
      <table class="table">
        <tr>
          <th>Process</th>
          <th>Reductions</th>
          <th>Memory (KB)</th>
          <th>Queue</th>
        </tr>
        <tr :for={p <- List.last(@samples).hot_processes}>
          <td>{p.module || p.pid}</td>
          <td>{p.reductions}</td>
          <td>{p.memory_kb}</td>
          <td class={p.message_queue > 0 && "warn"}>{p.message_queue}</td>
        </tr>
      </table>
    </div>
    """
  end

  attr(:observations, :any, required: true)
  attr(:open, :string, default: nil)

  # Observations the worker finalised, newest first.
  defp finished(assigns) do
    ~H"""
    <div class="finished">
      <h3>Finished observations</h3>
      <p :if={match?({:error, _}, @observations)} class="error">
        Unavailable: {inspect(elem(@observations, 1))}
      </p>
      <p :if={@observations == []} class="muted">
        None yet: a stopped observation is summarised here.
      </p>
      <ul :if={is_list(@observations)} class="modules">
        <li :for={o <- @observations}>
          <a href="#" phx-click="observation" phx-value-id={o.session_id}>
            {o.node} · {o.started_at} · {seconds(o[:duration_ms])} · {o[:snapshots_processed]} samples
          </a>
          <.profile_body :if={o.session_id == @open and is_map(o[:profile])} p={o.profile} />
        </li>
      </ul>
    </div>
    """
  end

  defp points(samples, key), do: Enum.map(samples, &%{value: &1.metrics[key]})

  defp seconds(ms) when is_integer(ms), do: "#{div(ms, 1000)} s"
  defp seconds(_ms), do: "–"

  # ---------------------------------------------------------------------------
  # Formatting
  # ---------------------------------------------------------------------------

  defp toggle(panel), do: JS.toggle_class("collapsed", to: "#panel-" <> panel)

  defp format_error({:error, {:runtime_read_failed, reason}}),
    do: "Reading the runtime failed: #{inspect(reason)}"

  defp format_error(other), do: inspect(other)

  defp beam({:ok, pulse}, key), do: get_in(pulse, [:beam, key]) || "–"

  defp ets({:ok, %{ets: %{tables: tables, total_memory_mb: mb}}}),
    do: "#{tables} tables · #{mb} MB"

  defp ets(_pulse), do: "–"

  defp warnings({:ok, pulse}), do: Map.get(pulse, :warnings, [])

  defp uptime(seconds) when is_integer(seconds) do
    h = div(seconds, 3600)
    m = div(rem(seconds, 3600), 60)
    if h > 0, do: "#{h} h #{m} min", else: "#{m} min"
  end

  defp uptime(_other), do: "–"

  defp alert(a) do
    unit = if a[:unit], do: " #{a.unit}", else: ""

    "#{a.type}: #{a[:value]}#{unit} (threshold #{a[:threshold]}#{unit}) for " <>
      "#{a[:duration_snapshots]} samples"
  end

  # Points scaled into the 200 × 40 view box, the largest value at the top.
  defp polyline(values) do
    {low, high} = Enum.min_max(values)
    span = if high == low, do: 1, else: high - low
    step = 200 / (length(values) - 1)

    values
    |> Enum.with_index()
    |> Enum.map_join(" ", fn {v, i} ->
      "#{Float.round(i * step, 1)},#{Float.round(38 - (v - low) / span * 36, 1)}"
    end)
  end

  defp not_running(%{monitor: %{phase: :not_running}}),
    do: " (burst profiling runs on the monitor node only)"

  defp not_running(_runtime), do: ""

  defp monitor_line(%{phase: :not_running}), do: "not running on this node"

  defp monitor_line(m),
    do:
      "phase #{m.phase} · #{m[:profiles_count]} profiles" <>
        if(m[:burst_active], do: " · burst in progress", else: "")

  defp observation_line(%{status: "observing"} = o),
    do:
      "observing #{o.node} since #{o.started_at} · #{o.snapshots_pushed} samples sent · " <>
        "#{o[:elapsed_seconds]} s"

  defp observation_line(%{last_observation: last}),
    do:
      "idle · last: #{last.node}, #{last.snapshots_pushed} samples, " <>
        "#{last.started_at} – #{last.stopped_at}"

  defp observation_line(_idle), do: "idle"

  defp observing?(%{observation: %{status: "observing"}}), do: true
  defp observing?(_runtime), do: false

  defp observe_result({:ok, %{status: "observing", node: node}}), do: "Observing #{node}."

  defp observe_result({:ok, %{status: "stopped"} = r}),
    do: "Stopped observing #{r.node} after #{r.snapshots_pushed} samples."

  defp observe_result({:ok, other}), do: inspect(other)

  defp observe_result({:error, %{error: error} = e}),
    do: Enum.join(Enum.reject([error, e[:detail]], &is_nil/1), ": ")

  defp observe_result({:error, other}), do: inspect(other)
end
