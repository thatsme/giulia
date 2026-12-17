defmodule Giulia.Runtime.CollectorTest do
  @moduledoc """
  Burst detection in Runtime.Collector: after a warm-up of idle samples, a
  spike of reductions per second over the idle baseline starts a capture,
  and three samples back near the baseline, or the capture limit, close it
  into a `:profile_ready` message. Rates are per second, so 500 ms capture
  samples compare with 5 s idle samples.
  """
  use ExUnit.Case, async: false

  alias Giulia.Runtime.Collector

  @node :"burst@test.local"

  setup do
    {:ok, state} = Collector.init([])
    %{state: %{state | profile_callback: self()}}
  end

  # Feeds {ts_ms, total_reductions} samples to detect_burst in order.
  defp feed(state, samples) do
    Enum.reduce(samples, state, fn {ts, total}, acc ->
      pulse = %{beam: %{reductions: total}}
      Collector.detect_burst(acc, @node, pulse, %{ts: ts}, ts)
    end)
  end

  # Idle at 1M reductions/s: eight samples 5 s apart, past the warm-up.
  @idle for i <- 0..7, do: {i * 5_000, i * 5_000_000}
  # 6M reductions/s over the next 5 s.
  @spike {40_000, 65_000_000}

  # Samples every 500 ms after the spike, at `per_second` reductions/s.
  defp capture(from_count, count, per_second) do
    for i <- from_count..(from_count + count - 1),
        do: {40_000 + i * 500, 65_000_000 + i * div(per_second, 2)}
  end

  test "a spike starts a capture and the return to baseline produces a profile", %{state: state} do
    state = feed(state, @idle ++ [@spike])
    assert state.mode == :capturing

    {last_ts, last_total} = List.last(capture(1, 2, 6_000_000))
    quiet = for i <- 1..3, do: {last_ts + i * 500, last_total + i * 500_000}
    state = feed(state, capture(1, 2, 6_000_000) ++ quiet)

    assert state.mode == :idle
    assert_received {:profile_ready, @node, snapshots}
    assert Enum.map(snapshots, & &1.ts) == [40_000, 40_500, 41_000, 41_500, 42_000, 42_500]
  end

  # Protects the minimum burst: one high idle sample from a short periodic
  # job, followed by quiet capture samples, used to be saved as a 4-sample
  # profile every few minutes.
  test "a spike with fewer than two high capture samples produces no profile",
       %{state: state} do
    {last_ts, last_total} = List.last(capture(1, 1, 6_000_000))
    quiet = for i <- 1..3, do: {last_ts + i * 500, last_total + i * 500_000}
    state = feed(state, @idle ++ [@spike] ++ capture(1, 1, 6_000_000) ++ quiet)

    assert state.mode == :idle
    assert state.burst_snapshots == []
    refute_received {:profile_ready, _, _}
    assert state.high_samples == 0
  end

  test "a spike straight back to baseline produces no profile", %{state: state} do
    quiet = for i <- 1..3, do: {40_000 + i * 500, 65_000_000 + i * 500_000}
    state = feed(state, @idle ++ [@spike] ++ quiet)

    assert state.mode == :idle
    refute_received {:profile_ready, _, _}
  end

  # Protects the per-second comparison: per sample, a 500 ms capture sample
  # at the spike rate is smaller than a 5 s idle sample at the baseline rate,
  # and the capture used to end after three samples.
  test "a sustained spike sampled every 500 ms keeps the capture open", %{state: state} do
    state = feed(state, @idle ++ [@spike] ++ capture(1, 6, 6_000_000))

    assert state.mode == :capturing
    refute_received {:profile_ready, _, _}
  end

  # Protects the warm-up: a baseline learnt while the node is still starting
  # is far below its idle level, and the old rule detected a burst at once.
  test "no burst is detected during the warm-up", %{state: state} do
    starting = [{0, 0}, {5_000, 100_000}, {10_000, 200_000}]
    state = feed(state, starting ++ [{15_000, 30_000_000}, {20_000, 60_000_000}])

    assert state.mode == :idle
  end

  # Protects the capture limit: when the idle level rises for good, activity
  # never falls under the old baseline, and the capture used to stay open
  # forever, growing its snapshot list.
  test "a capture that never quietens ends at the limit and the baseline is learnt again",
       %{state: state} do
    state = feed(state, @idle ++ [@spike] ++ capture(1, 239, 6_000_000))

    assert state.mode == :idle
    assert state.baseline_reductions == nil
    assert state.idle_samples == 0
    assert_received {:profile_ready, @node, snapshots}
    assert length(snapshots) == 240
  end

  test "the first sample of a node only records its total", %{state: state} do
    state = feed(state, [{0, 999_000_000_000}])
    assert state.mode == :idle
    assert state.baseline_reductions == nil
  end

  test "steady activity is not a burst", %{state: state} do
    state = feed(state, for(i <- 0..20, do: {i * 5_000, i * 5_000_000}))
    assert state.mode == :idle
    refute_received {:profile_ready, _, _}
  end

  test "two samples with the same time do not divide by zero", %{state: state} do
    state = feed(state, [{0, 0}, {0, 1_000}])
    assert state.mode == :idle
  end

  test "a total that goes down (node restarted) counts as no activity", %{state: state} do
    state = feed(state, @idle ++ [{40_000, 100}, {45_000, 200}])
    assert state.mode == :idle
    assert state.baseline_reductions >= 0
  end
end
