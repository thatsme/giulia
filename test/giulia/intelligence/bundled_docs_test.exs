defmodule Giulia.Intelligence.BundledDocsTest do
  @moduledoc """
  The daemon serves the client documents of its own build, with a hash a
  client compares against its local copy, identically over REST and MCP.
  """
  use ExUnit.Case, async: true

  import Plug.Test

  alias Giulia.Intelligence.{BundledDocs, ReportRules}
  alias Giulia.MCP.Dispatch.Discovery

  defp get(path) do
    conn(:get, path) |> Giulia.Daemon.Endpoint.call(Giulia.Daemon.Endpoint.init([]))
  end

  defp sha256(text), do: Base.encode16(:crypto.hash(:sha256, text), case: :lower)

  describe "fetch/2" do
    # Protects: the served text is the embedded file, hashed over its bytes.
    test "skill is SKILL.md, report_rules is the embedded REPORT_RULES.md" do
      {:ok, skill} = BundledDocs.fetch("skill", nil)
      assert skill.content =~ "Giulia"
      assert skill.sha256 == sha256(skill.content)
      assert skill.bytes == byte_size(skill.content)
      assert skill.build == Giulia.Version.build()

      {:ok, rules} = BundledDocs.fetch("report_rules", nil)
      assert rules.content == ReportRules.bundled()
    end

    # Protects: a current local copy is not downloaded again.
    test "a matching hash answers current without the text, in any case and with spaces" do
      {:ok, %{sha256: hash}} = BundledDocs.fetch("skill", nil)

      for given <- [hash, String.upcase(hash), " #{hash}\n"] do
        assert {:ok, doc} = BundledDocs.fetch("skill", given)
        assert doc.current == true
        refute Map.has_key?(doc, :content)
      end
    end

    # Protects: a drifted local copy gets the current text.
    test "a different hash answers stale with the text" do
      {:ok, doc} = BundledDocs.fetch("skill", sha256("an old copy"))
      assert doc.current == false
      assert doc.content =~ "Giulia"
    end

    test "an empty hash behaves as no hash" do
      {:ok, doc} = BundledDocs.fetch("report_rules", "")
      refute Map.has_key?(doc, :current)
      assert is_binary(doc.content)
    end

    test "an unknown, empty or nil name is refused" do
      for name <- ["api", "", nil, "SKILL"] do
        assert {:error, :unknown_doc} = BundledDocs.fetch(name, nil)
      end
    end
  end

  test "list/0 gives every document's hash without its text" do
    docs = BundledDocs.list()
    assert Enum.map(docs, & &1.name) == BundledDocs.names()

    for doc <- docs do
      refute Map.has_key?(doc, :content)
      {:ok, full} = BundledDocs.fetch(doc.name, nil)
      assert doc.sha256 == full.sha256
    end
  end

  describe "GET /api/discovery/docs" do
    test "without name lists the documents" do
      conn = get("/api/discovery/docs")
      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)
      assert Enum.map(body["docs"], & &1["name"]) == ["skill", "report_rules"]
      assert body["build"] == Giulia.Version.build()
    end

    test "with name and a stale hash answers the text" do
      conn = get("/api/discovery/docs?name=skill&sha256=#{sha256("old")}")
      assert conn.status == 200
      body = Jason.decode!(conn.resp_body)
      assert body["current"] == false
      assert body["content"] =~ "Giulia"
    end

    test "an unknown name answers 404 with the available names" do
      conn = get("/api/discovery/docs?name=nope")
      assert conn.status == 404
      assert Jason.decode!(conn.resp_body)["available"] == ["skill", "report_rules"]
    end
  end

  describe "MCP discovery_docs" do
    test "is routed to Dispatch.Discovery.docs" do
      assert {Discovery, :docs} = Giulia.MCP.ToolSchema.handler_for("discovery_docs")
    end

    # Protects: REST and MCP answer the same document the same way.
    test "answers what REST answers" do
      {:ok, %{sha256: hash}} = BundledDocs.fetch("report_rules", nil)
      rest = Jason.decode!(get("/api/discovery/docs?name=report_rules&sha256=#{hash}").resp_body)

      {:ok, mcp} = Discovery.docs(%{"name" => "report_rules", "sha256" => hash})
      assert Jason.decode!(Jason.encode!(mcp)) == rest

      {:ok, mcp_list} = Discovery.docs(%{})

      assert Jason.decode!(Jason.encode!(mcp_list)) ==
               Jason.decode!(get("/api/discovery/docs").resp_body)
    end

    test "an unknown name is an error naming the available documents" do
      assert {:error, message} = Discovery.docs(%{"name" => "nope"})
      assert message =~ "skill, report_rules"
    end
  end
end
