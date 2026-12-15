defmodule Giulia.ApplicationL3Test do
  @moduledoc """
  The ArcadeDB (L3) history belongs to the node that analyses projects:
  the monitor runs no L3 processes, so two nodes never write and prune the
  same project's history. (The role is read from `GIULIA_ROLE`; switching
  it in a test would leak into background work of other tests, so the
  monitor's runtime behaviour is checked on the running containers.)
  """
  use ExUnit.Case, async: true

  # Protects: the L3 processes stay in the root supervisor's tree but are
  # role-conditional (skipped on the monitor), as Giulia's own supervision
  # analysis reads application.ex.
  test "the L3 processes are conditional children of the root supervisor" do
    root =
      %{"lib/giulia/application.ex" => %{}}
      |> Giulia.Knowledge.Supervision.extract()
      |> Enum.find(&(&1.key == "Giulia.Supervisor"))

    refute root.children_unresolved
    by_key = Map.new(root.children, &{&1.key, &1})

    for child <- ["Giulia.Storage.Arcade.Indexer", "Giulia.Storage.Arcade.Consolidator"] do
      assert by_key[child].conditional, "#{child} must be role-conditional"
    end

    refute by_key["Giulia.Context.Store"].conditional
  end
end
