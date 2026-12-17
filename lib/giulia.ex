defmodule Giulia do
  @moduledoc """
  Giulia: a persistent, local-first code intelligence daemon for Elixir.

  It indexes projects into ASTs, a knowledge graph and embeddings, and
  answers structural, dependency and runtime questions over REST and MCP.
  It calls no language model and never edits the analysed source. The
  supervision tree is in `Giulia.Application`; the HTTP API in
  `Giulia.Daemon.Endpoint`.
  """
end
