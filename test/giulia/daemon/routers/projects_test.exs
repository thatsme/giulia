Code.require_file("../../../support/github_stand_in.exs", __DIR__)

defmodule Giulia.Daemon.Routers.ProjectsTest do
  @moduledoc """
  The project source routes: off by default, and closed to requests a web page
  could send.
  """
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test

  alias Giulia.Projects.Sources
  alias Giulia.Test.GitHubStandIn

  @moduletag capture_log: true
  @base "/api/projects/sources"
  @body ~s({"url": "https://github.com/acme/app"})

  setup do
    hub = GitHubStandIn.new()
    on_exit(fn -> GitHubStandIn.delete(hub) end)
    %{hub: hub}
  end

  defp managed(%{hub: hub}) do
    GitHubStandIn.enable()
    start_supervised!({Sources, GitHubStandIn.options(hub)})
    :ok
  end

  defp request(method, path, body \\ nil, headers \\ []) do
    headers = if body, do: [{"content-type", "application/json"} | headers], else: headers

    conn =
      Enum.reduce(headers, conn(method, path, body), fn {name, value}, conn ->
        # Plug refuses to set `host` through put_req_header/3.
        %{conn | req_headers: [{name, value} | conn.req_headers]}
      end)

    conn = Giulia.Daemon.Endpoint.call(conn, [])
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  describe "without GIULIA_MANAGED_PROJECTS=true" do
    # Protects a workstation, whose projects root is its own source tree.
    test "every request is refused and nothing runs", %{hub: hub} do
      refute Sources.enabled?()
      assert Process.whereis(Sources) == nil

      for {method, path} <- [
            {:get, @base},
            {:get, @base <> "/save"},
            {:post, @base <> "/load"},
            {:post, @base <> "/app/pause"},
            {:post, @base <> "/app/resume"},
            {:put, @base <> "/app"},
            {:post, @base <> "/app/update"},
            {:delete, @base <> "/app?delete_files=true"}
          ] do
        assert {403, %{"error" => message}} = request(method, path, @body)
        assert message =~ "GIULIA_MANAGED_PROJECTS"
      end

      assert File.ls!(hub.root) == []
    end

    test "only the exact value true enables it" do
      for value <- ["", "false", "1", "TRUE"] do
        GitHubStandIn.set_env("GIULIA_MANAGED_PROJECTS", value)
        refute Sources.enabled?()
      end
    end

    test "the monitor never manages projects" do
      GitHubStandIn.enable()
      assert Sources.enabled?()
      previous = System.get_env("GIULIA_ROLE")
      System.put_env("GIULIA_ROLE", "monitor")

      enabled? =
        try do
          Sources.enabled?()
        after
          if previous,
            do: System.put_env("GIULIA_ROLE", previous),
            else: System.delete_env("GIULIA_ROLE")
        end

      refute enabled?
    end
  end

  describe "when enabled" do
    setup :managed

    test "a source is added, listed, updated and removed" do
      assert {200, %{"sources" => [], "count" => 0}} = request(:get, @base)
      assert {202, %{"source" => %{"name" => "app"}}} = request(:put, @base <> "/app", @body)
      assert {200, %{"count" => 1}} = request(:get, @base)

      # No such repository: the failure belongs to the source, not to the PUT.
      GitHubStandIn.wait_until(fn -> GitHubStandIn.source("app").state == "failed" end)
      assert {202, _} = request(:post, @base <> "/app/update")
      GitHubStandIn.wait_until(fn -> GitHubStandIn.source("app").state == "failed" end)

      assert {200, %{"source" => paused}} = request(:post, @base <> "/app/pause")
      assert %{"state" => "paused", "paused" => true} = paused
      assert {409, _} = request(:post, @base <> "/app/update")
      assert {202, _} = request(:post, @base <> "/app/resume")
      assert {404, _} = request(:post, @base <> "/none/pause")
      GitHubStandIn.wait_until(fn -> GitHubStandIn.source("app").state == "failed" end)

      assert {200, %{"files_deleted" => false}} = request(:delete, @base <> "/app")
      assert {404, _} = request(:delete, @base <> "/app")
      assert {404, _} = request(:post, @base <> "/app/update")
    end

    test "the list is saved, and loaded after a dry run" do
      list = ~s({"sources": [{"name": "app", "url": "https://github.com/acme/app"}]})
      assert {200, %{"added" => ["app"]}} = request(:post, @base <> "/load?dry_run=true", list)
      assert {200, %{"sources" => []}} = request(:get, @base <> "/save")
      assert {202, %{"added" => ["app"]}} = request(:post, @base <> "/load", list)
      assert {202, %{"skipped" => ["app"]}} = request(:post, @base <> "/load", list)

      assert {200, %{"sources" => [source]}} = request(:get, @base <> "/save")

      assert source == %{
               "name" => "app",
               "url" => "https://github.com/acme/app.git",
               "branch" => nil,
               "credential" => nil
             }

      assert {422, _} = request(:post, @base <> "/load?dry_run=yes", list)
      assert {422, _} = request(:post, @base <> "/load", "[]")
      assert {422, _} = request(:post, @base <> "/load")
    end

    test "errors have the documented status", %{hub: hub} do
      File.mkdir_p!(Path.join(hub.root, "taken"))
      assert {409, _} = request(:put, @base <> "/taken", @body)
      assert {422, _} = request(:put, @base <> "/%2e%2e", @body)
      assert {422, _} = request(:put, @base <> "/a%2Fb", @body)
      assert {422, _} = request(:put, @base <> "/-x", @body)
      assert {422, _} = request(:put, @base <> "/app", "[]")
      assert {422, _} = request(:put, @base <> "/app")
      assert {422, _} = request(:delete, @base <> "/app?delete_files=yes")
      assert {404, _} = request(:put, @base <> "/", @body)
      assert {200, %{"count" => 0}} = request(:get, @base)
    end

    # Protects: a page open in a browser on a trusted machine cannot add code
    # that the worker would then compile and run.
    test "a request from another site is refused" do
      for origin <- ["https://example.org", "null", "http://localhost:9999"] do
        headers = [{"host", "localhost:4000"}, {"origin", origin}]
        assert {403, _} = request(:put, @base <> "/app", @body, headers)
        assert {403, _} = request(:post, @base <> "/app/update", nil, headers)
        assert {403, _} = request(:delete, @base <> "/app", nil, headers)
        assert {403, _} = request(:post, @base <> "/app/pause", nil, headers)
        assert {403, _} = request(:post, @base <> "/load", ~s({"sources": []}), headers)
      end

      own = [{"host", "localhost:4000"}, {"origin", "http://localhost:4000"}]
      assert {202, _} = request(:put, @base <> "/app", @body, own)
    end

    test "a body that is not JSON is refused" do
      for type <- ["text/plain", "application/x-www-form-urlencoded"] do
        conn = :put |> conn(@base <> "/app", @body) |> put_req_header("content-type", type)
        error = catch_error(Giulia.Daemon.Endpoint.call(conn, []))
        assert Plug.Exception.status(Map.get(error, :reason, error)) == 415
      end

      conn = conn(:put, @base <> "/app", @body)
      conn = %{conn | req_headers: [{"content-length", "#{byte_size(@body)}"}]}
      assert Giulia.Daemon.Endpoint.call(conn, []).status == 415
      assert {200, %{"count" => 0}} = request(:get, @base)
    end
  end

  # Protects: the routes are found through discovery, and adding code to the
  # worker is not offered to MCP clients.
  test "the routes are in discovery and are not MCP tools" do
    {200, %{"count" => count}} = request(:get, "/api/discovery/skills?category=projects")
    assert count == 8
    tools = Giulia.MCP.ToolSchema.all_tools()
    refute Enum.any?(tools, &(inspect(&1) =~ "projects_sources"))
  end
end
