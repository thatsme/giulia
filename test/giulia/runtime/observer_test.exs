defmodule Giulia.Runtime.ObserverTest do
  @moduledoc """
  The samples an observation keeps for the monitor interface: each collect
  adds one, the last 20 are kept, and reductions are reported per second
  since the previous sample, not as the node's total. Collects are driven
  directly on an observing state of this node; the push to the worker
  fails (nothing listens on the URL), which must not lose the sample.
  """
  use ExUnit.Case, async: true

  alias Giulia.Runtime.Observer

  setup do
    {:ok, state} = Observer.init([])

    observing = %{
      state
      | status: :observing,
        node: Atom.to_string(node()),
        worker_url: "http://127.0.0.1:1",
        interval_ms: 3_600_000,
        session_id: "obs_test",
        started_at: "2026-12-17T08:00:00Z"
    }

    %{state: observing}
  end

  defp collect(state, times) do
    Enum.reduce(1..times, state, fn _, acc ->
      {:noreply, acc} = Observer.handle_info(:collect, acc)
      acc
    end)
  end

  test "the first sample reports no rate; the next one a rate, not the total", %{state: state} do
    state = collect(state, 1)
    Enum.each(1..20_000, &Integer.to_string/1)
    # Over a second apart, the rate is below the difference between the two
    # totals, itself below the total: a total reported as the rate fails.
    Process.sleep(1_100)
    state = collect(state, 1)

    [first, second] = state.recent
    assert first.metrics.reductions_per_sec == 0
    rate = second.metrics.reductions_per_sec
    assert rate > 0
    assert rate < :erlang.statistics(:reductions) |> elem(0)
    assert first.metrics.process_count > 0
    assert is_list(second.hot_processes)
  end

  test "a failed push to the worker keeps the sample but does not count it", %{state: state} do
    state = collect(state, 1)
    assert length(state.recent) == 1
    assert state.snapshots_pushed == 0
  end

  test "only the last 20 samples are kept", %{state: state} do
    state = collect(state, 21)
    assert length(state.recent) == 20
  end

  test "a node that cannot be read gives a zero sample and no rate", %{state: state} do
    state = collect(%{state | node: "nobody@unreachable.invalid"}, 2)

    assert Enum.map(state.recent, & &1.metrics.reductions_per_sec) == [0, 0]
    assert state.last_reductions == nil
  end

  test "an idle observer has no samples" do
    {:ok, state} = Observer.init([])
    assert {:reply, [], ^state} = Observer.handle_call(:recent_samples, self(), state)
  end
end
