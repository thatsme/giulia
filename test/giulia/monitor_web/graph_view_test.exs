defmodule Giulia.MonitorWeb.GraphViewTest do
  @moduledoc """
  What the canvas draws from the loaded modules and edges (namespace
  grouping, edges following their ends) and the patch that brings a
  browser from what it holds to a new view.
  """
  use ExUnit.Case, async: true

  alias Giulia.MonitorWeb.GraphView

  defp mod(id, extra \\ %{}), do: Map.merge(%{id: id, label: id, zone: "green", score: 1}, extra)

  defp modules(ids), do: Map.new(ids, &{&1, mod(&1)})

  defp edge(s, t, label \\ "calls"), do: %{source: s, target: t, label: label}

  defp ids(elements), do: elements |> Enum.map(& &1.id) |> Enum.sort()

  @mods ["App.A.One", "App.A.Two", "App.B.Three", "Lone"]

  describe "render/3" do
    test "without grouping every module is drawn as itself" do
      view = GraphView.render(modules(@mods), [edge("App.A.One", "App.B.Three")])

      assert ids(view.nodes) == Enum.sort(@mods)
      assert [%{id: "App.A.One|App.B.Three|calls", label: "calls"}] = view.edges
    end

    test "grouping draws a prefix shared by several modules as one node" do
      mods = Map.put(modules(@mods), "App.A.Two", mod("App.A.Two", %{zone: "red", score: 9}))
      view = GraphView.render(mods, [], group_depth: 2)

      assert ids(view.nodes) == ["App.B.Three", "Lone", "group:App.A"]
      group = Enum.find(view.nodes, &(&1.id == "group:App.A"))
      assert %{members: 2, zone: "red", score: 9, group: "App.A"} = group
    end

    test "a group of one draws the module itself" do
      view =
        GraphView.render(modules(["App.B.Three", "App.A.One", "App.A.Two"]), [], group_depth: 2)

      assert "App.B.Three" in ids(view.nodes)
    end

    test "an opened prefix and a kept module are not grouped" do
      opened =
        GraphView.render(modules(@mods), [], group_depth: 2, expanded: MapSet.new(["App.A"]))

      assert "App.A.One" in ids(opened.nodes)

      kept = GraphView.render(modules(@mods), [], group_depth: 1, keep: MapSet.new(["App.A.One"]))
      assert ids(kept.nodes) == ["App.A.One", "Lone", "group:App"]
    end

    test "edges follow their ends; inner and parallel edges collapse" do
      edges = [
        edge("App.A.One", "App.A.Two"),
        edge("App.A.One", "App.B.Three"),
        edge("App.A.Two", "App.B.Three"),
        edge("App.A.One", "App.B.Three", "references")
      ]

      view = GraphView.render(modules(@mods), edges, group_depth: 2)

      assert ids(view.edges) == [
               "group:App.A|App.B.Three|calls",
               "group:App.A|App.B.Three|references"
             ]
    end

    test "edges with an end not loaded are left out; labels may be atoms" do
      view =
        GraphView.render(modules(["Lone", "App.A.One"]), [
          edge("Lone", "Gone"),
          edge("Lone", "App.A.One", :calls)
        ])

      assert ids(view.edges) == ["Lone|App.A.One|calls"]
    end

    test "nothing loaded draws nothing" do
      assert GraphView.render(%{}, [edge("A", "B")], group_depth: 1) == %{
               nodes: [],
               edges: [],
               owner: %{}
             }
    end

    test "a group depth of nil or deeper than every name groups nothing" do
      for depth <- [nil, 10] do
        assert ids(GraphView.render(modules(@mods), [], group_depth: depth).nodes) ==
                 Enum.sort(@mods)
      end
    end
  end

  describe "drawn_ids/2" do
    test "names the nodes that draw the given modules, once each" do
      view = GraphView.render(modules(@mods), [], group_depth: 2)

      assert Enum.sort(GraphView.drawn_ids(view, ["App.A.One", "App.A.Two", "Lone", "Gone"])) ==
               ["Lone", "group:App.A"]

      assert GraphView.drawn_ids(view, []) == []
    end
  end

  describe "diff/2" do
    test "an empty browser receives everything" do
      view = GraphView.render(modules(["A", "B"]), [edge("A", "B")])
      patch = GraphView.diff(%{}, view)

      assert ids(patch.nodes) == ["A", "B"]
      assert ids(patch.edges) == ["A|B|calls"]
      assert patch.remove == []
    end

    test "the same view again sends nothing" do
      view = GraphView.render(modules(["A", "B"]), [edge("A", "B")])
      %{sent: sent} = GraphView.diff(%{}, view)

      assert %{nodes: [], edges: [], remove: []} = GraphView.diff(sent, view)
    end

    test "new elements are sent, changed ones resent, gone ones removed" do
      %{sent: sent} = GraphView.diff(%{}, GraphView.render(modules(["A", "B"]), [edge("A", "B")]))

      next =
        GraphView.render(
          %{"A" => mod("A", %{zone: "red"}), "C" => mod("C")},
          [edge("A", "C")]
        )

      patch = GraphView.diff(sent, next)

      assert ids(patch.nodes) == ["A", "C"]
      assert ids(patch.edges) == ["A|C|calls"]
      assert Enum.sort(patch.remove) == ["A|B|calls", "B"]
      assert Map.keys(patch.sent) |> Enum.sort() == ["A", "A|C|calls", "C"]
    end
  end
end
