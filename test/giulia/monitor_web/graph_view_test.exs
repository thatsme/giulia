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
               owner: %{},
               left_out: 0
             }
    end

    test "a group depth of nil or deeper than every name groups nothing" do
      for depth <- [nil, 10] do
        assert ids(GraphView.render(modules(@mods), [], group_depth: depth).nodes) ==
                 Enum.sort(@mods)
      end
    end
  end

  describe "render/3 filters" do
    defp fan(id, fan_in, fan_out, score \\ 1),
      do: {id, mod(id, %{fan_in: fan_in, fan_out: fan_out, score: score})}

    test "edges of a hidden kind are not drawn; the kind is the label before ':'" do
      edges = [edge("A", "B", "calls:xref"), edge("A", "B", "depends_on"), edge("A", "B", :calls)]
      view = GraphView.render(modules(["A", "B"]), edges, hidden_kinds: MapSet.new(["calls"]))

      assert ids(view.edges) == ["A|B|depends_on"]
      assert ids(view.nodes) == ["A", "B"]
    end

    test "hiding no kind, or a kind no edge has, draws every edge" do
      edges = [edge("A", "B", "calls"), edge("A", "B", "references")]

      for hidden <- [MapSet.new(), MapSet.new(["implements"])] do
        assert length(GraphView.render(modules(["A", "B"]), edges, hidden_kinds: hidden).edges) ==
                 2
      end
    end

    test "modules below the minimum fan-in or fan-out are left out and counted" do
      mods = Map.new([fan("A", 0, 3), fan("B", 2, 0), fan("C", 2, 2)])
      view = GraphView.render(mods, [edge("A", "C")], min_fan_in: 1, min_fan_out: 1)

      assert ids(view.nodes) == ["C"]
      assert view.edges == []
      assert view.left_out == 2
    end

    test "minimums of 0 keep every module" do
      mods = Map.new([fan("A", 0, 0), fan("B", 0, 0)])
      assert GraphView.render(mods, [], min_fan_in: 0, min_fan_out: 0).left_out == 0
    end

    test "a kept module passes every filter and counts against the cap" do
      mods = Map.new([fan("Focus", 0, 0, 0), fan("A", 5, 5, 9), fan("B", 5, 5, 3)])

      view =
        GraphView.render(mods, [],
          keep: MapSet.new(["Focus"]),
          min_fan_in: 1,
          max_nodes: 2
        )

      assert ids(view.nodes) == ["A", "Focus"]
      assert view.left_out == 1
    end

    test "the cap keeps the highest scores, ties by name" do
      mods = Map.new([fan("A", 0, 0, 1), fan("B", 0, 0, 7), fan("C", 0, 0, 1)])

      assert ids(GraphView.render(mods, [], max_nodes: 2).nodes) == ["A", "B"]
      assert GraphView.render(mods, [], max_nodes: 2).left_out == 1
    end

    test "a cap smaller than the kept modules draws only those" do
      mods = Map.new([fan("K1", 0, 0), fan("K2", 0, 0), fan("A", 0, 0, 9)])
      view = GraphView.render(mods, [], keep: MapSet.new(["K1", "K2"]), max_nodes: 1)

      assert ids(view.nodes) == ["K1", "K2"]
      assert view.left_out == 1
    end

    test "no cap and a cap above the count draw everything" do
      for cap <- [nil, 100] do
        assert GraphView.render(modules(@mods), [], max_nodes: cap).left_out == 0
      end
    end
  end

  describe "edge_kinds/1" do
    test "kinds of the edges, once each, sorted" do
      edges = [edge("A", "B", "references"), edge("A", "C", "calls:xref"), edge("B", "C", :calls)]
      assert GraphView.edge_kinds(edges) == ["calls", "references"]
      assert GraphView.edge_kinds([]) == []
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
