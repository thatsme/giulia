defmodule Giulia.Knowledge.MetricVersionTest do
  @moduledoc """
  A cached metric is served only while the graph it was computed from is
  the one published: after a new graph, entries of the old one are
  recomputed, never served, and a warm-up computed from an older graph is
  discarded.
  """
  use ExUnit.Case, async: false

  alias Giulia.Knowledge.Store

  @table :giulia_knowledge_graphs

  setup do
    project = "/tmp/giulia_metric_version_#{System.unique_integer([:positive])}"

    on_exit(fn ->
      for key <- [:graph, :graph_version, :metrics, :metrics_version],
          do: :ets.delete(@table, {key, project})
    end)

    %{project: project}
  end

  defp seed_metrics(project, metrics, version) do
    :ets.insert(@table, [{{:metrics, project}, metrics}, {{:metrics_version, project}, version}])
  end

  defp metrics(project) do
    [{_, metrics}] = :ets.lookup(@table, {:metrics, project})
    metrics
  end

  test "every graph written gets a new version", %{project: project} do
    assert Store.graph_version(project) == 0
    :ok = Store.rebuild(project, %{})
    assert Store.graph_version(project) == 1
    :ok = Store.rebuild(project, %{})
    assert Store.graph_version(project) == 2
  end

  # Protects R7: after a publish, a metric of the previous graph is never
  # served next to the new graph.
  test "a metric of an older graph is recomputed", %{project: project} do
    :ok = Store.rebuild(project, %{})
    version = Store.graph_version(project)

    seed_metrics(project, %{heatmap: :from_this_graph}, version)
    assert Store.heatmap(project) == :from_this_graph

    seed_metrics(project, %{heatmap: :from_the_old_graph}, version - 1)
    refute Store.heatmap(project) == :from_the_old_graph
  end

  test "a warm-up computed from an older graph is discarded", %{project: project} do
    :ok = Store.rebuild(project, %{})
    old = Store.graph_version(project)
    :ok = Store.rebuild(project, %{})

    GenServer.cast(Store, {:metrics_ready, project, %{heatmap: :late}, old})
    :sys.get_state(Store)

    refute metrics(project)[:heatmap] == :late
  end

  test "a warm-up of the current graph is stored", %{project: project} do
    :ok = Store.rebuild(project, %{})
    current = Store.graph_version(project)

    GenServer.cast(Store, {:metrics_ready, project, %{heatmap: :warm}, current})
    :sys.get_state(Store)

    assert Store.heatmap(project) == :warm
  end
end
