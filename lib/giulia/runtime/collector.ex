defmodule Giulia.Runtime.Collector do
  @moduledoc """
  Periodic Runtime Snapshot Collector — Temporal Awareness.

  GenServer that periodically calls `Inspector.pulse/1` and stores
  results in an ETS ring buffer. Enables trend detection, alert
  generation, and temporal queries ("memory grew 40% in 10 minutes").

  ## Multi-Node Support

  Watches one or more BEAM nodes. Default: `[:local]` (self only).
  Call `watch_node/1` to add a remote node (e.g., after AutoConnect
  establishes a distributed Erlang connection).

  ## Burst Detection (Monitor Mode)

  When watching a remote node, the Collector detects activity bursts
  (e.g., a scan starting on the worker) by monitoring reductions/s.
  On spike detection, switches to high-frequency sampling (500ms).
  When activity drops, emits a `:profile_ready` notification.

  State machine: IDLE (poll 5s) -> CAPTURING (sample 500ms) -> back to IDLE.

  ## Performance

  `pulse/1` is cheap (5 BIFs). `top_processes/2` is expensive (iterates
  every PID). During idle mode, top_processes is only collected every
  `@heavy_tick_interval` ticks (~4 minutes). During capture mode,
  top_processes is collected every tick (500ms — need full data).
  """

  use GenServer

  alias Giulia.Runtime.Inspector

  require Logger

  @default_idle_interval 5_000
  @default_capture_interval 500
  @default_buffer_size 600
  @ets_table :giulia_runtime_snapshots

  # Collect top_processes every Nth tick during idle (expensive: iterates all PIDs)
  @heavy_tick_interval 4

  # Burst detection: switch to capturing when reductions/s exceeds 3x baseline
  @burst_spike_multiplier 3
  # Return to idle when activity drops below 1.5x baseline for N consecutive samples
  @burst_drop_multiplier 1.5
  @burst_drop_consecutive 3
  # No burst is detected until the baseline has this many idle samples
  # (30 s at the idle interval): a node that is still starting sets a
  # baseline far below its real idle level.
  @burst_warmup_samples 6
  # A capture ends after this many samples (2 min at the capture interval)
  # even if activity stays high; the baseline is then learnt again, so a
  # lasting change in the idle level cannot keep a capture open.
  @burst_max_samples 240
  # A capture that falls back to baseline with fewer capture samples above
  # it than this is dropped without a profile: the spike was one idle
  # sample of a short periodic job, not a burst.
  @burst_min_high_samples 2

  # Alert thresholds
  @high_memory_mb 512
  @high_process_count 50_000
  @high_run_queue 5
  @high_message_queue 100

  # ============================================================================
  # Public API
  # ============================================================================

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Add a remote node to the watch list. Called by AutoConnect after
  establishing a distributed Erlang connection.
  """
  @spec watch_node(atom()) :: :ok
  def watch_node(node_atom) when is_atom(node_atom) do
    GenServer.cast(__MODULE__, {:watch_node, node_atom})
  end

  @doc """
  Set the PID that receives `{:profile_ready, node, snapshots}` after a burst.
  Called by Monitor GenServer during WATCH phase setup.
  """
  @spec set_profile_callback(pid()) :: :ok
  def set_profile_callback(pid) when is_pid(pid) do
    GenServer.cast(__MODULE__, {:set_profile_callback, pid})
  end

  @doc """
  Returns the last N snapshots for a node.
  """
  @spec history(atom(), keyword()) :: list(map())
  def history(node_ref \\ :local, opts \\ []) do
    last_n = Keyword.get(opts, :last, 20)

    @ets_table
    |> ets_safe_tab()
    |> case do
      nil ->
        []

      _tab ->
        node_key = resolve_key(node_ref)

        :ets.select(@ets_table, [
          {{{node_key, :_}, :_}, [], [:"$_"]}
        ])
        |> Enum.sort_by(fn {{_, ts}, _} -> ts end, :desc)
        |> Enum.take(last_n)
        |> Enum.map(fn {{_, _ts}, snapshot} -> snapshot end)
        |> Enum.reverse()
    end
  end

  @doc """
  Returns a time-series for a single metric.
  """
  @spec trend(atom(), atom()) :: list(map())
  def trend(node_ref \\ :local, metric \\ :memory) do
    snapshots = history(node_ref, last: 20)

    Enum.map(snapshots, fn snapshot ->
      value = extract_metric(snapshot, metric)
      %{timestamp: snapshot[:timestamp], value: value}
    end)
  end

  @doc """
  Returns active alerts with duration information.
  """
  @spec alerts(atom()) :: list(map())
  def alerts(node_ref \\ :local) do
    snapshots = history(node_ref)

    if Enum.empty?(snapshots) do
      []
    else
      latest = List.last(snapshots)
      check_alerts(snapshots, latest)
    end
  end

  @doc """
  Returns whether the collector is actively collecting for any node.
  """
  @spec active?() :: boolean()
  def active? do
    case ets_safe_tab(@ets_table) do
      nil -> false
      _tab -> :ets.info(@ets_table, :size) > 0
    end
  end

  @doc """
  Returns the current collector mode (:idle or :capturing) and watched nodes.
  """
  @spec status() :: map()
  def status do
    GenServer.call(__MODULE__, :status)
  end

  # ============================================================================
  # GenServer Callbacks
  # ============================================================================

  @impl true
  @spec init(keyword()) :: {:ok, map()}
  def init(opts) do
    idle_interval = Keyword.get(opts, :idle_interval_ms, @default_idle_interval)
    capture_interval = Keyword.get(opts, :capture_interval_ms, @default_capture_interval)
    buffer_size = Keyword.get(opts, :buffer_size, @default_buffer_size)
    node_ref = Keyword.get(opts, :node, :local)

    # Create ETS table for ring buffer
    if :ets.whereis(@ets_table) == :undefined do
      :ets.new(@ets_table, [:named_table, :ordered_set, :public])
    end

    state = %{
      idle_interval: idle_interval,
      capture_interval: capture_interval,
      buffer_size: buffer_size,
      nodes: [node_ref],
      tick_count: 0,
      # Burst detection state
      mode: :idle,
      baseline_reductions: nil,
      idle_samples: 0,
      high_samples: 0,
      last_reductions: %{},
      drop_count: 0,
      burst_snapshots: [],
      # Profile callback (set by Monitor GenServer)
      profile_callback: nil
    }

    # Start first collection after a short delay (let the system stabilize)
    Process.send_after(self(), :collect, 5_000)

    {:ok, state}
  end

  @impl true
  @spec handle_cast(term(), map()) :: {:noreply, map()}
  def handle_cast({:watch_node, node_atom}, state) do
    if node_atom in state.nodes do
      {:noreply, state}
    else
      Logger.info("Collector: now watching node #{node_atom}")
      {:noreply, %{state | nodes: state.nodes ++ [node_atom]}}
    end
  end

  def handle_cast({:set_profile_callback, pid}, state) do
    Logger.info("Collector: profile callback set to #{inspect(pid)}")
    {:noreply, %{state | profile_callback: pid}}
  end

  @impl true
  @spec handle_call(term(), GenServer.from(), map()) :: {:reply, term(), map()}
  def handle_call(:status, _from, state) do
    {:reply, %{mode: state.mode, nodes: state.nodes, tick_count: state.tick_count}, state}
  end

  @impl true
  @spec handle_info(term(), map()) :: {:noreply, map()}
  def handle_info(:collect, state) do
    state = do_collect_all(state)

    # Schedule next collection based on mode
    interval = if state.mode == :capturing, do: state.capture_interval, else: state.idle_interval
    Process.send_after(self(), :collect, interval)

    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ============================================================================
  # Collection Logic
  # ============================================================================

  defp do_collect_all(state) do
    Enum.reduce(state.nodes, state, fn node_ref, acc ->
      do_collect(acc, node_ref)
    end)
  end

  defp do_collect(state, node_ref) do
    # During capture mode, always collect top_processes (need full data)
    # During idle mode, only on heavy ticks (expensive)
    heavy_tick? = state.mode == :capturing or rem(state.tick_count, @heavy_tick_interval) == 0

    case Inspector.pulse(node_ref) do
      {:ok, pulse} ->
        top_procs =
          if heavy_tick? do
            case Inspector.top_processes(node_ref, :reductions) do
              {:ok, procs} -> Enum.take(procs, 10)
              _ -> []
            end
          else
            []
          end

        snapshot = %{
          timestamp: pulse.timestamp,
          pulse: pulse,
          top_processes: top_procs
        }

        node_key = resolve_key(node_ref)
        ts = System.monotonic_time(:millisecond)

        # Insert into ring buffer
        :ets.insert(@ets_table, {{node_key, ts}, snapshot})

        # Trim old entries beyond buffer_size
        trim_buffer(node_key, state.buffer_size)

        # Burst detection (only for remote nodes, not :local)
        state =
          if node_ref != :local and node_ref != node() do
            detect_burst(state, node_ref, pulse, snapshot, ts)
          else
            state
          end

        %{state | tick_count: state.tick_count + 1}

      {:error, reason} ->
        Logger.debug("Collector: pulse failed for #{inspect(node_ref)}: #{inspect(reason)}")
        state
    end
  end

  # ============================================================================
  # Burst Detection
  # ============================================================================

  # Reductions are compared per second: idle samples are 5 s apart and
  # capture samples 500 ms apart, so a per-sample difference would make a
  # capture sample look like a tenth of the idle baseline. The first sample
  # of a node only records its total.
  @doc false
  @spec detect_burst(map(), atom(), map(), map(), integer()) :: map()
  def detect_burst(state, node_ref, pulse, snapshot, ts) do
    current = {pulse.beam.reductions, ts}
    previous = Map.get(state.last_reductions, node_ref)
    state = put_in(state.last_reductions[node_ref], current)

    case previous do
      nil -> state
      previous -> step_burst(state, node_ref, snapshot, reductions_per_second(previous, current))
    end
  end

  defp reductions_per_second({prev_total, prev_ts}, {total, ts}) do
    div(max(total - prev_total, 0) * 1000, max(ts - prev_ts, 1))
  end

  defp step_burst(%{mode: :idle} = state, node_ref, snapshot, rate) do
    # Rolling average of idle reductions/s
    baseline = state.baseline_reductions || max(rate, 1)
    idle_samples = state.idle_samples + 1

    state = %{
      state
      | baseline_reductions: trunc(baseline * 0.8 + rate * 0.2),
        idle_samples: idle_samples
    }

    if idle_samples > @burst_warmup_samples and baseline > 0 and
         rate > baseline * @burst_spike_multiplier do
      Logger.info(
        "Collector: burst detected on #{node_ref} — reductions/s #{rate} vs baseline #{baseline}. Switching to capture mode."
      )

      %{state | mode: :capturing, drop_count: 0, high_samples: 0, burst_snapshots: [snapshot]}
    else
      state
    end
  end

  defp step_burst(%{mode: :capturing} = state, node_ref, snapshot, rate) do
    state = %{state | burst_snapshots: state.burst_snapshots ++ [snapshot]}

    {drop_count, high_samples} =
      if rate < state.baseline_reductions * @burst_drop_multiplier,
        do: {state.drop_count + 1, state.high_samples},
        else: {0, state.high_samples + 1}

    state = %{state | drop_count: drop_count, high_samples: high_samples}

    cond do
      drop_count >= @burst_drop_consecutive and high_samples < @burst_min_high_samples ->
        Logger.info(
          "Collector: spike on #{node_ref} too short for a burst (#{high_samples} high samples) — no profile."
        )

        back_to_idle(state)

      drop_count >= @burst_drop_consecutive ->
        end_burst(state, node_ref, "activity back to baseline")

      length(state.burst_snapshots) >= @burst_max_samples ->
        end_burst(state, node_ref, "capture limit reached")

      true ->
        state
    end
  end

  defp end_burst(state, node_ref, why) do
    Logger.info(
      "Collector: burst ended on #{node_ref} (#{why}) — #{length(state.burst_snapshots)} snapshots captured. Producing profile."
    )

    if state.profile_callback do
      send(state.profile_callback, {:profile_ready, node_ref, state.burst_snapshots})
    end

    back_to_idle(state)
  end

  defp back_to_idle(state) do
    %{
      state
      | mode: :idle,
        drop_count: 0,
        burst_snapshots: [],
        baseline_reductions: nil,
        idle_samples: 0,
        high_samples: 0
    }
  end

  # ============================================================================
  # Buffer Management
  # ============================================================================

  defp trim_buffer(node_key, max_size) do
    entries =
      :ets.select(@ets_table, [
        {{{node_key, :_}, :_}, [], [:"$_"]}
      ])

    if length(entries) > max_size do
      entries
      |> Enum.sort_by(fn {{_, ts}, _} -> ts end, :asc)
      |> Enum.take(length(entries) - max_size)
      |> Enum.each(fn {key, _} -> :ets.delete(@ets_table, key) end)
    end
  end

  # ============================================================================
  # Alert Detection
  # ============================================================================

  defp check_alerts(snapshots, latest) do
    alerts = []
    beam = latest[:pulse][:beam] || %{}

    # Memory alert
    alerts =
      if (beam[:memory_mb] || 0) > @high_memory_mb do
        duration =
          alert_duration(snapshots, fn s ->
            (s[:pulse][:beam][:memory_mb] || 0) > @high_memory_mb
          end)

        [
          %{
            type: "high_memory",
            value: beam[:memory_mb],
            threshold: @high_memory_mb,
            unit: "MB",
            duration_snapshots: duration
          }
          | alerts
        ]
      else
        alerts
      end

    # Process count alert
    alerts =
      if (beam[:processes] || 0) > @high_process_count do
        duration =
          alert_duration(snapshots, fn s ->
            (s[:pulse][:beam][:processes] || 0) > @high_process_count
          end)

        [
          %{
            type: "high_process_count",
            value: beam[:processes],
            threshold: @high_process_count,
            duration_snapshots: duration
          }
          | alerts
        ]
      else
        alerts
      end

    # Run queue alert
    alerts =
      if (beam[:run_queue] || 0) > @high_run_queue do
        duration =
          alert_duration(snapshots, fn s ->
            (s[:pulse][:beam][:run_queue] || 0) > @high_run_queue
          end)

        [
          %{
            type: "run_queue_pressure",
            value: beam[:run_queue],
            threshold: @high_run_queue,
            duration_snapshots: duration
          }
          | alerts
        ]
      else
        alerts
      end

    # Message queue alert (check top processes for queue buildup)
    top_procs =
      snapshots
      |> Enum.reverse()
      |> Enum.find_value([], fn s -> if s[:top_processes] != [], do: s[:top_processes] end)

    queue_offenders =
      Enum.filter(top_procs, fn p ->
        (p[:message_queue] || p.message_queue || 0) > @high_message_queue
      end)

    alerts =
      if queue_offenders != [] do
        offender_info =
          Enum.map(queue_offenders, fn p ->
            %{module: p[:module] || p.module, queue: p[:message_queue] || p.message_queue}
          end)

        [
          %{
            type: "message_queue_buildup",
            offenders: offender_info,
            threshold: @high_message_queue
          }
          | alerts
        ]
      else
        alerts
      end

    # Memory growth alert (>20% over the snapshot window)
    alerts = check_memory_growth(snapshots, alerts)

    Enum.reverse(alerts)
  end

  defp alert_duration(snapshots, predicate) do
    snapshots
    |> Enum.reverse()
    |> Enum.take_while(predicate)
    |> length()
  end

  defp check_memory_growth(snapshots, alerts) when length(snapshots) < 3, do: alerts

  defp check_memory_growth(snapshots, alerts) do
    first_mem = get_in(List.first(snapshots), [:pulse, :beam, :memory_mb]) || 0
    last_mem = get_in(List.last(snapshots), [:pulse, :beam, :memory_mb]) || 0

    if first_mem > 0 do
      growth_pct = Float.round((last_mem - first_mem) / first_mem * 100, 1)

      if growth_pct > 20.0 do
        [
          %{
            type: "memory_growth",
            from_mb: first_mem,
            to_mb: last_mem,
            growth_pct: growth_pct,
            over_snapshots: length(snapshots)
          }
          | alerts
        ]
      else
        alerts
      end
    else
      alerts
    end
  end

  # ============================================================================
  # Helpers
  # ============================================================================

  defp extract_metric(snapshot, :memory),
    do: get_in(snapshot, [:pulse, :beam, :memory_mb])

  defp extract_metric(snapshot, :processes),
    do: get_in(snapshot, [:pulse, :beam, :processes])

  defp extract_metric(snapshot, :run_queue),
    do: get_in(snapshot, [:pulse, :beam, :run_queue])

  defp extract_metric(snapshot, :ets_memory),
    do: get_in(snapshot, [:pulse, :ets, :total_memory_mb])

  defp extract_metric(snapshot, _),
    do: get_in(snapshot, [:pulse, :beam, :memory_mb])

  defp resolve_key(:local), do: node()
  defp resolve_key(n) when is_atom(n), do: n
  defp resolve_key(n) when is_binary(n), do: Giulia.Daemon.Helpers.safe_to_node_atom(n)

  defp ets_safe_tab(table) do
    case :ets.whereis(table) do
      :undefined -> nil
      ref -> ref
    end
  end
end
