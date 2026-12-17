defmodule Giulia.Runtime.CollectorTest do
  @moduledoc """
  Burst detection in Runtime.Collector: a spike of reductions per second
  over the idle baseline starts a capture, and three samples back near the
  baseline close it into a `:profile_ready` message. Rates are per second,
  so 500 ms capture samples compare with 5 s idle samples.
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

  # Idle at 1M reductions/s for three 5 s samples.
  @idle [{0, 0}, {5_000, 5_000_000}, {10_000, 10_000_000}]

  test "a spike starts a capture and the return to baseline produces a profile", %{state: state} do
    state = feed(state, @idle ++ [{15_000, 40_000_000}])
    assert state.mode == :capturing

    state =
      feed(state, [
        {15_500, 43_000_000},
        {16_000, 43_500_000},
        {16_500, 44_000_000},
        {17_000, 44_500_000}
      ])

    assert state.mode == :idle
    assert_received {:profile_ready, @node, snapshots}
    assert Enum.map(snapshots, & &1.ts) == [15_000, 15_500, 16_000, 16_500, 17_000]
  end

  # Protects the per-second comparison: per sample, a 500 ms capture sample
  # at the spike rate is smaller than a 5 s idle sample at the baseline rate,
  # and the capture used to end after three samples.
  test "a sustained spike sampled every 500 ms keeps the capture open", %{state: state} do
    state = feed(state, @idle ++ [{15_000, 40_000_000}])

    state =
      feed(state, for(i <- 1..6, do: {15_000 + i * 500, 40_000_000 + i * 3_000_000}))

    assert state.mode == :capturing
    refute_received {:profile_ready, _, _}
  end

  test "the first sample of a node only records its total", %{state: state} do
    state = feed(state, [{0, 999_000_000_000}])
    assert state.mode == :idle
    assert state.baseline_reductions == nil
  end

  test "steady activity is not a burst", %{state: state} do
    state = feed(state, for(i <- 0..10, do: {i * 5_000, i * 5_000_000}))
    assert state.mode == :idle
    refute_received {:profile_ready, _, _}
  end

  test "two samples with the same time do not divide by zero", %{state: state} do
    state = feed(state, [{0, 0}, {0, 1_000}])
    assert state.mode == :idle
  end

  test "a total that goes down (node restarted) counts as no activity", %{state: state} do
    state = feed(state, @idle ++ [{15_000, 100}, {20_000, 200}])
    assert state.mode == :idle
    assert state.baseline_reductions >= 0
  end
end
