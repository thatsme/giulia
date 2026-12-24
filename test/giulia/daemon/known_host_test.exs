Code.require_file("../../support/github_stand_in.exs", __DIR__)

defmodule Giulia.Daemon.KnownHostTest do
  @moduledoc """
  Protects against DNS rebinding: a page whose own domain name resolves to the
  daemon sends that name as both `Origin` and `Host`, so the two agree.
  """
  use ExUnit.Case, async: false

  import Plug.Conn, only: [put_req_header: 3]
  import Plug.Test, only: [conn: 3]

  alias Giulia.Daemon.KnownHost
  alias Giulia.MonitorWeb.Endpoint
  alias Giulia.Test.GitHubStandIn

  @foreign ["evil.example", "localhost.evil.example", "127.0.0.1.evil.example", "localhost.", ""]

  setup do
    GitHubStandIn.set_env("GIULIA_ALLOWED_HOSTS", "giulia.internal, Other.internal")
    :ok
  end

  test "localhost, IP addresses and the listed names are known" do
    for host <-
          ~w(localhost LOCALHOST 127.0.0.1 192.0.2.7 [::1] ::1) ++
            ~w(giulia.internal GIULIA.internal other.internal),
        do: assert(KnownHost.known?(host), host)
  end

  test "any other name is not, and neither is a malformed one" do
    for host <- @foreign ++ ["1", "127.1", "256.0.0.1", "giulia", "a.giulia.internal", <<255>>],
        do: refute(KnownHost.known?(host), inspect(host))
  end

  test "with nothing listed, names other than localhost are unknown" do
    for value <- ["", " , "] do
      GitHubStandIn.set_env("GIULIA_ALLOWED_HOSTS", value)
      refute KnownHost.known?("giulia.internal")
      refute KnownHost.known?("")
      assert KnownHost.known?("localhost")
    end
  end

  # As a server sees the request: the header and the host taken from it.
  defp from(method, path, host, body) do
    %{conn(method, path, body) | host: host, req_headers: [{"host", host <> ":4001"}]}
    |> put_req_header("origin", "http://" <> host <> ":4001")
    |> put_req_header("content-type", "application/json")
  end

  describe "the project and token endpoints" do
    setup do
      hub = GitHubStandIn.new()
      GitHubStandIn.enable()
      on_exit(fn -> GitHubStandIn.delete(hub) end)
      start_supervised!({Giulia.Projects.Sources, GitHubStandIn.options(hub)})
      %{hub: hub}
    end

    test "refuse a foreign Host equal to the Origin", %{hub: hub} do
      source = ~s({"url": "https://github.com/acme/app"})
      token = ~s({"token": "invented_token_of_a_test"})

      for host <- @foreign,
          {method, path, body} <- [
            {:get, "sources", nil},
            {:put, "sources/app", source},
            {:post, "sources/app/update", nil},
            {:delete, "sources/app", nil},
            {:get, "credentials", nil},
            {:put, "credentials/team", token},
            {:delete, "credentials/team", nil}
          ] do
        conn = from(method, "/api/projects/" <> path, host, body)
        conn = Giulia.Daemon.Endpoint.call(conn, [])
        assert conn.status == 403, "#{method} #{path} as #{inspect(host)}: #{conn.status}"
        assert conn.resp_body =~ "GIULIA_ALLOWED_HOSTS"
      end

      assert {:ok, []} = Giulia.Projects.Sources.list()
      assert {:ok, []} = Giulia.Projects.Sources.credentials()
      assert File.ls!(hub.root) == []
    end

    test "answer a known one" do
      for host <- ["localhost", "192.0.2.7", "giulia.internal"] do
        token = ~s({"token": "invented_token_of_a_test"})
        conn = from(:put, "/api/projects/credentials/team", host, token)
        assert Giulia.Daemon.Endpoint.call(conn, []).status == 204
      end
    end
  end

  describe "the monitor interface" do
    setup do
      options =
        Endpoint.start_options(http: [ip: {127, 0, 0, 1}, port: 0], server: true)

      ExUnit.CaptureLog.capture_log(fn -> start_supervised!({Endpoint, options}) end)
      {:ok, {_ip, port}} = Endpoint.server_info(:http)
      %{port: port}
    end

    # The status of a request over a real connection: the socket is upgraded
    # by the server, which a request built for a test does not reach.
    defp status(port, path, host, origin, headers \\ []) do
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

      :ok =
        :gen_tcp.send(socket, [
          "GET #{path} HTTP/1.1\r\nHost: #{host}:#{port}\r\nOrigin: http://#{origin}:#{port}\r\n",
          headers,
          "\r\n"
        ])

      {:ok, "HTTP/1.1 " <> <<code::binary-size(3), _::binary>>} = :gen_tcp.recv(socket, 0, 5_000)
      :gen_tcp.close(socket)
      String.to_integer(code)
    end

    defp socket_status(port, host, origin) do
      status(port, "/live/websocket?vsn=2.0.0", host, origin, [
        "Connection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\n",
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
      ])
    end

    @tag :capture_log
    test "refuses pages and socket to a foreign Host equal to the Origin", %{port: port} do
      for path <- ~w(/ui /ui/projects /ui/config //ui/projects),
          do: assert(status(port, path, "evil.example", "evil.example") == 403, path)

      assert socket_status(port, "evil.example", "evil.example") == 403
    end

    @tag :capture_log
    test "serves both to a known one, and the socket to its own pages only", %{port: port} do
      for host <- ["localhost", "127.0.0.1", "giulia.internal"] do
        assert status(port, "/ui/projects", host, host) == 200
        assert socket_status(port, host, host) == 101
      end

      # An address is known as a Host; that does not make it a trusted Origin.
      assert socket_status(port, "localhost", "192.0.2.7") == 403
      assert socket_status(port, "localhost", "evil.example") == 403
    end

    test "leaves the daemon API as it was", %{port: port} do
      assert status(port, "/health", "giulia-monitor", "giulia-monitor") == 200
    end
  end
end
