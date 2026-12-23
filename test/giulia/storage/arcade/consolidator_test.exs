defmodule Giulia.Storage.Arcade.ConsolidatorTest do
  use ExUnit.Case, async: true

  alias Giulia.Storage.Arcade.Consolidator

  # ============================================================================
  # status/0
  # ============================================================================

  describe "status/0" do
    test "returns initial state" do
      state = Consolidator.status()
      assert is_map(state)
      assert state.run_count >= 0
      assert Map.has_key?(state, :last_run)
      assert Map.has_key?(state, :last_result)
      assert Map.has_key?(state, :interval)
    end
  end
end
