defmodule Giulia.Intelligence.BundledDocs do
  @moduledoc """
  The client-facing documents the daemon serves through
  `GET /api/discovery/docs` and the `discovery_docs` MCP tool: `SKILL.md`
  (how to use the API) and `docs/REPORT_RULES.md` (how to write a report).

  Both are embedded at compile time, so the daemon always serves the copy
  that belongs to its own build. Each document carries the SHA-256 of its
  bytes: a client hashes its local copy, passes the hash, and learns whether
  that copy is current without downloading the text again.
  """

  alias Giulia.Intelligence.ReportRules

  @skill_path Path.expand("../../../SKILL.md", __DIR__)
  @external_resource @skill_path
  @skill File.read!(@skill_path)

  @names ["skill", "report_rules"]

  @doc "The names of the served documents."
  @spec names() :: [String.t()]
  def names, do: @names

  @doc "Every document's name, size and hash, without its text."
  @spec list() :: [map()]
  def list do
    Enum.map(@names, fn name -> Map.delete(describe(name, text(name)), :content) end)
  end

  @doc """
  One document. Without `client_sha256` the text is included. With it, the
  answer says whether that hash matches (`current`), and includes the text
  only when it does not.
  """
  @spec fetch(String.t() | nil, String.t() | nil) :: {:ok, map()} | {:error, :unknown_doc}
  def fetch(name, client_sha256) when name in @names do
    doc = describe(name, text(name))

    case client_sha256 do
      hash when is_binary(hash) and hash != "" ->
        current = String.downcase(String.trim(hash)) == doc.sha256
        doc = Map.put(doc, :current, current)
        {:ok, if(current, do: Map.delete(doc, :content), else: doc)}

      _ ->
        {:ok, doc}
    end
  end

  def fetch(_name, _client_sha256), do: {:error, :unknown_doc}

  defp text("skill"), do: @skill
  defp text("report_rules"), do: ReportRules.bundled()

  defp describe(name, text) do
    %{
      name: name,
      sha256: Base.encode16(:crypto.hash(:sha256, text), case: :lower),
      bytes: byte_size(text),
      build: Giulia.Version.build(),
      content: text
    }
  end
end
