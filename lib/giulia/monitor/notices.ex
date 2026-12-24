defmodule Giulia.Monitor.Notices do
  @moduledoc """
  Notices published over `Phoenix.PubSub` (`Giulia.PubSub`) for the monitor
  interface: a project's knowledge graph published, each telemetry event
  recorded by `Giulia.Monitor.Store`, and a change of the project sources.

  Both nodes start `Giulia.PubSub`, and its process groups span the
  connected nodes, so a process on the monitor receives what the worker
  publishes. Topics carry the publishing node: worker and monitor each
  index projects and record their own events, and a subscriber chooses
  whose notices it receives.

  Messages:

    * `{:graph_ready, project_path}` on `graph_topic(node)`: a graph for
      `project_path` was published on `node` (after a build or a warm
      restore).
    * `{:monitor_event, event}` on `events_topic(node)`: `event` as stored
      by `Giulia.Monitor.Store`.
    * `:sources_changed` on `sources_topic(node)`: a project source of
      `node` was added or removed, or its state changed
      (`Giulia.Projects.Sources`).
  """

  @pubsub Giulia.PubSub

  @doc "Topic of the graph-ready notices published on `node`."
  @spec graph_topic(node()) :: String.t()
  def graph_topic(node), do: "graph_ready:" <> Atom.to_string(node)

  @doc "Topic of the telemetry events recorded on `node`."
  @spec events_topic(node()) :: String.t()
  def events_topic(node), do: "monitor_events:" <> Atom.to_string(node)

  @doc "Topic of the project source notices published on `node`."
  @spec sources_topic(node()) :: String.t()
  def sources_topic(node), do: "project_sources:" <> Atom.to_string(node)

  @doc "Publish that the project sources of this node changed."
  @spec sources_changed() :: :ok | {:error, term()}
  def sources_changed,
    do: Phoenix.PubSub.broadcast(@pubsub, sources_topic(node()), :sources_changed)

  @doc "Subscribe the calling process to the project source notices of `node`."
  @spec subscribe_sources(node()) :: :ok | {:error, term()}
  def subscribe_sources(node), do: Phoenix.PubSub.subscribe(@pubsub, sources_topic(node))

  @doc "Publish that the graph of `project_path` was published on this node."
  @spec graph_ready(String.t()) :: :ok | {:error, term()}
  def graph_ready(project_path) do
    Phoenix.PubSub.broadcast(@pubsub, graph_topic(node()), {:graph_ready, project_path})
  end

  @doc "Publish a telemetry event recorded on this node."
  @spec event(map()) :: :ok | {:error, term()}
  def event(event) do
    Phoenix.PubSub.broadcast(@pubsub, events_topic(node()), {:monitor_event, event})
  end

  @doc "Subscribe the calling process to the graph-ready notices of `node`."
  @spec subscribe_graph(node()) :: :ok | {:error, term()}
  def subscribe_graph(node), do: Phoenix.PubSub.subscribe(@pubsub, graph_topic(node))

  @doc "Subscribe the calling process to the telemetry events of `node`."
  @spec subscribe_events(node()) :: :ok | {:error, term()}
  def subscribe_events(node), do: Phoenix.PubSub.subscribe(@pubsub, events_topic(node))
end
