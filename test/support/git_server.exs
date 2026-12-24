defmodule Giulia.Test.GitServer do
  @moduledoc """
  A Git server on this machine that asks for a password, as GitHub does for a
  private repository: Git's own `git http-backend` behind basic
  authentication, over the repositories of `Giulia.Test.GitHubStandIn`.

  While it answers, it records the command line of every process, so a test
  can see what a running Git command shows of itself.
  """
  @behaviour Plug

  import Plug.Conn

  @doc "Start the server for `hub`, asking for `token`; returns its base address."
  @spec start(map(), String.t()) :: String.t()
  def start(hub, token) do
    seen = ExUnit.Callbacks.start_supervised!({Agent, fn -> %{token: token, lines: []} end})
    Process.put(__MODULE__, seen)
    plug = {__MODULE__, root: Path.join(hub.dir, "remote"), agent: seen}

    server =
      ExUnit.Callbacks.start_supervised!(
        {Bandit, plug: plug, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    "http://127.0.0.1:#{port}/"
  end

  @doc "Ask for `token` from now on."
  @spec expect(String.t()) :: :ok
  def expect(token), do: Agent.update(Process.get(__MODULE__), &%{&1 | token: token})

  @doc "The command lines seen while the server answered."
  @spec command_lines() :: [String.t()]
  def command_lines, do: Agent.get(Process.get(__MODULE__), & &1.lines)

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts) do
    lines = Enum.map(Path.wildcard("/proc/[0-9]*/cmdline"), &read/1)
    Agent.update(opts[:agent], &%{&1 | lines: Enum.uniq(lines ++ &1.lines)})
    token = Agent.get(opts[:agent], & &1.token)

    if get_req_header(conn, "authorization") ==
         [Plug.BasicAuth.encode_basic_auth("x-access-token", token)],
       do: backend(conn, opts[:root]),
       else:
         conn |> put_resp_header("www-authenticate", "Basic realm=\"x\"") |> send_resp(401, "")
  end

  defp read(file) do
    case File.read(file) do
      {:ok, text} -> String.replace(text, "\0", " ")
      {:error, _} -> ""
    end
  end

  defp backend(conn, root) do
    {:ok, body, conn} = read_body(conn, length: 50_000_000)
    file = Path.join(root, "request_#{System.unique_integer([:positive])}")
    File.write!(file, body)

    env = [
      {"GIT_PROJECT_ROOT", root},
      {"GIT_HTTP_EXPORT_ALL", "1"},
      {"PATH_INFO", conn.request_path},
      {"REQUEST_METHOD", conn.method},
      {"QUERY_STRING", conn.query_string},
      {"CONTENT_TYPE", header(conn, "content-type")},
      {"HTTP_CONTENT_ENCODING", header(conn, "content-encoding")},
      {"GIT_PROTOCOL", header(conn, "git-protocol")},
      {"CONTENT_LENGTH", "#{byte_size(body)}"}
    ]

    {output, 0} = System.cmd("sh", ["-c", "git http-backend < #{file}"], env: env)
    File.rm!(file)
    [head, content] = String.split(output, "\r\n\r\n", parts: 2)

    headers =
      for line <- String.split(head, "\r\n"),
          do: List.to_tuple(String.split(line, ": ", parts: 2))

    {status, headers} = List.keytake(headers, "Status", 0) || {{"Status", "200"}, headers}
    {code, _} = Integer.parse(elem(status, 1))

    headers
    |> Enum.reduce(conn, fn {name, value}, conn ->
      put_resp_header(conn, String.downcase(name), value)
    end)
    |> send_resp(code, content)
  end

  defp header(conn, name), do: List.first(get_req_header(conn, name), "")
end
