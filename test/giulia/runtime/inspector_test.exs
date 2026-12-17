defmodule Giulia.Runtime.InspectorTest do
  @moduledoc """
  `Inspector.pulse/1` reports the node's total reductions: the Collector's
  burst detection reads `beam.reductions`, and without it no burst is ever
  detected.
  """
  use ExUnit.Case, async: true

  alias Giulia.Runtime.Inspector

  test "pulse reports a growing reductions total" do
    {:ok, first} = Inspector.pulse(:local)
    Enum.each(1..10_000, &Integer.to_string/1)
    {:ok, second} = Inspector.pulse(:local)

    assert is_integer(first.beam.reductions) and first.beam.reductions > 0
    assert second.beam.reductions > first.beam.reductions
  end

  test "pulse of an unreachable node is an error, not a zero reading" do
    assert {:error, _} = Inspector.pulse(:"nobody@nowhere.invalid")
  end
end
