defmodule Giulia.MonitorWeb.GraphView do
  @moduledoc """
  What the graph canvas shows, from the modules and edges a viewer has
  loaded, and what to send the browser to get there.

  `render/3` first filters the modules and edges, then groups them.

    * Edge kinds: an edge's kind is its label up to the first `:`
      (`"calls:xref"` is a `calls` edge); edges of a hidden kind are not
      drawn.
    * Minimum fan-in and fan-out: a module below either is not drawn.
    * Node cap: at most `max_nodes` modules are drawn, the highest scores
      first; `left_out` counts those the filters and the cap removed.

  The modules kept apart (the focus, the selected module) pass every
  filter.

  Namespace grouping: with a group depth `n`, the modules whose name has
  more than `n` segments are drawn as one node per `n`-segment prefix
  (`"group:" <> prefix`), unless the prefix is expanded, the module is
  kept apart, or the group would hold a single module. Edges follow their
  ends to the drawn nodes; edges inside one drawn node are dropped and
  parallel ones merged.

  `diff/2` compares a rendered view with what the browser holds
  (element id => data) and answers the elements to add or update and the
  ids to remove.
  """

  @type element :: %{required(:id) => String.t(), optional(atom()) => term()}
  @type view :: %{
          nodes: [element()],
          edges: [element()],
          owner: %{String.t() => String.t()},
          left_out: non_neg_integer()
        }

  @zone_rank %{"green" => 0, "yellow" => 1, "red" => 2}

  @doc """
  Draw `modules` (id => node data) and `edges` (`%{source, target, label}`;
  edges with an end outside `modules` are left out).

  Options:

    * `:group_depth` — `nil` (no grouping) or a positive integer;
    * `:expanded` — prefixes drawn as their modules (`MapSet`);
    * `:keep` — modules never grouped nor filtered out (`MapSet`);
    * `:hidden_kinds` — edge kinds not drawn (`MapSet`);
    * `:min_fan_in`, `:min_fan_out` — default 0;
    * `:max_nodes` — `nil` (no cap) or a positive integer.

  `owner` maps each drawn module to the id of the node that draws it.
  """
  @spec render(%{String.t() => map()}, [map()], keyword()) :: view()
  def render(modules, edges, opts \\ []) do
    shown = filter_modules(modules, opts)
    hidden_kinds = Keyword.get(opts, :hidden_kinds, MapSet.new())
    edges = Enum.reject(edges, &(edge_kind(&1.label) in hidden_kinds))
    owner = owners(shown, opts)

    nodes =
      shown
      |> Enum.group_by(fn {id, _data} -> owner[id] end, fn {_id, data} -> data end)
      |> Enum.map(fn
        {id, [data]} when id == data.id -> data
        {"group:" <> prefix = id, members} -> group_node(id, prefix, members)
      end)
      |> Enum.sort_by(& &1.id)

    drawn_edges =
      edges
      |> Enum.filter(&(Map.has_key?(owner, &1.source) and Map.has_key?(owner, &1.target)))
      |> Enum.map(fn e -> {owner[e.source], owner[e.target], to_string(e.label)} end)
      |> Enum.reject(fn {s, t, _label} -> s == t end)
      |> Enum.uniq()
      |> Enum.map(fn {s, t, label} ->
        %{id: "#{s}|#{t}|#{label}", source: s, target: t, label: label}
      end)

    %{
      nodes: nodes,
      edges: drawn_edges,
      owner: owner,
      left_out: map_size(modules) - map_size(shown)
    }
  end

  @doc "The kinds of `edges` (label up to the first `:`), sorted."
  @spec edge_kinds([map()]) :: [String.t()]
  def edge_kinds(edges) do
    edges
    |> Enum.map(&edge_kind(&1.label))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp edge_kind(label), do: label |> to_string() |> String.split(":", parts: 2) |> hd()

  defp filter_modules(modules, opts) do
    keep = Keyword.get(opts, :keep, MapSet.new())
    min_in = Keyword.get(opts, :min_fan_in, 0)
    min_out = Keyword.get(opts, :min_fan_out, 0)

    {kept, rest} = Enum.split_with(modules, fn {id, _data} -> id in keep end)

    passing =
      Enum.filter(rest, fn {_id, data} ->
        Map.get(data, :fan_in, 0) >= min_in and Map.get(data, :fan_out, 0) >= min_out
      end)

    Map.new(kept ++ cap(passing, Keyword.get(opts, :max_nodes), length(kept)))
  end

  defp cap(modules, nil, _taken), do: modules

  defp cap(modules, max, taken) do
    modules
    |> Enum.sort_by(fn {id, data} -> {-Map.get(data, :score, 0), id} end)
    |> Enum.take(max(max - taken, 0))
  end

  defp owners(modules, opts) do
    depth = Keyword.get(opts, :group_depth)
    expanded = Keyword.get(opts, :expanded, MapSet.new())
    keep = Keyword.get(opts, :keep, MapSet.new())

    prefixed =
      Map.new(modules, fn {id, _data} ->
        prefix = group_prefix(id, depth)

        cond do
          prefix == nil -> {id, id}
          id in keep or prefix in expanded -> {id, id}
          true -> {id, "group:" <> prefix}
        end
      end)

    # A group of one draws the module itself.
    sizes = Enum.frequencies(Map.values(prefixed))

    Map.new(prefixed, fn {id, owner} ->
      if sizes[owner] == 1, do: {id, id}, else: {id, owner}
    end)
  end

  defp group_prefix(_id, nil), do: nil

  defp group_prefix(id, depth) when is_integer(depth) and depth > 0 do
    segments = String.split(id, ".")
    if length(segments) > depth, do: segments |> Enum.take(depth) |> Enum.join(".")
  end

  defp group_node(id, prefix, members) do
    %{
      id: id,
      label: prefix <> ".* (#{length(members)})",
      group: prefix,
      members: length(members),
      zone: Enum.max_by(Enum.map(members, &Map.get(&1, :zone, "green")), &@zone_rank[&1]),
      score: members |> Enum.map(&Map.get(&1, :score, 0)) |> Enum.max()
    }
  end

  @doc """
  The ids of the drawn nodes that draw any of `modules` (for an overlay).
  """
  @spec drawn_ids(view(), [String.t()]) :: [String.t()]
  def drawn_ids(%{owner: owner}, modules) do
    modules
    |> Enum.map(&owner[&1])
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  @doc """
  What to send a browser holding `sent` (element id => data) for it to
  show `view`: the nodes and edges that are new or whose data changed, and
  the ids to remove. `sent` is the new state of the browser.
  """
  @spec diff(%{String.t() => map()}, view()) :: %{
          nodes: [element()],
          edges: [element()],
          remove: [String.t()],
          sent: %{String.t() => map()}
        }
  def diff(sent, %{nodes: nodes, edges: edges}) do
    now = Map.new(nodes ++ edges, &{&1.id, &1})

    %{
      nodes: Enum.filter(nodes, &(sent[&1.id] != &1)),
      edges: Enum.filter(edges, &(sent[&1.id] != &1)),
      remove: sent |> Map.keys() |> Enum.reject(&Map.has_key?(now, &1)),
      sent: now
    }
  end
end
