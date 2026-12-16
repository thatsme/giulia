defmodule Giulia.MonitorWeb.GraphView do
  @moduledoc """
  What the graph canvas shows, from the modules and edges a viewer has
  loaded, and what to send the browser to get there.

  `render/3` applies namespace grouping: with a group depth `n`, the
  modules whose name has more than `n` segments are drawn as one node per
  `n`-segment prefix (`"group:" <> prefix`), unless the prefix is expanded,
  the module is kept apart (the focus, the selected module), or the group
  would hold a single module. Edges follow their ends to the drawn nodes;
  edges inside one drawn node are dropped and parallel ones merged.

  `diff/2` compares a rendered view with what the browser holds
  (element id => data) and answers the elements to add or update and the
  ids to remove.
  """

  @type element :: %{required(:id) => String.t(), optional(atom()) => term()}
  @type view :: %{nodes: [element()], edges: [element()], owner: %{String.t() => String.t()}}

  @zone_rank %{"green" => 0, "yellow" => 1, "red" => 2}

  @doc """
  Draw `modules` (id => node data) and `edges` (`%{source, target, label}`;
  edges with an end outside `modules` are left out).

  Options: `:group_depth` (`nil`, no grouping, or a positive integer),
  `:expanded` (prefixes drawn as their modules) and `:keep` (modules never
  grouped), both `MapSet`s. `owner` maps each module to the id of the node
  that draws it.
  """
  @spec render(%{String.t() => map()}, [map()], keyword()) :: view()
  def render(modules, edges, opts \\ []) do
    owner = owners(modules, opts)

    nodes =
      modules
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

    %{nodes: nodes, edges: drawn_edges, owner: owner}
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
