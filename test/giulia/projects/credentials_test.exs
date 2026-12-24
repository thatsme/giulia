Code.require_file("../../support/github_stand_in.exs", __DIR__)
Code.require_file("../../support/git_server.exs", __DIR__)

defmodule Giulia.Projects.CredentialsTest do
  @moduledoc """
  Private repositories, against a local Git server that asks for a password:
  a token gives access, a wrong or missing one is a state and never a hang,
  and the token is found in the token file and nowhere else.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Giulia.Test.GitHubStandIn, except: [new: 0]
  import Phoenix.ConnTest, only: [build_conn: 0, get: 2]
  import Phoenix.LiveViewTest
  import Plug.Test, only: [conn: 3]

  alias Giulia.Context.Indexer
  alias Giulia.Projects.{Credentials, Sources, Token}
  alias Giulia.Test.{GitHubStandIn, GitServer}

  @endpoint Giulia.MonitorWeb.Endpoint
  @moduletag capture_log: true

  # Invented, in the form of a GitHub token. The halves are joined here so
  # that this file does not hold the searched text.
  @token "github_pat_" <> "Zq7Vw2Kx9Lm4Np6Rt8Sy"
  @other "github_pat_" <> "Aa1Bb2Cc3Dd4Ee5Ff6Gg"
  @files %{"GIULIA.md" => "# fixture\n", "lib/a.ex" => "defmodule Priv.A do\nend\n"}

  setup do
    enable()
    hub = GitHubStandIn.new()

    on_exit(fn ->
      for name <- File.ls!(hub.root), path = Path.join(hub.root, name) do
        wait_until(fn -> Indexer.forget(path) == :ok end)
        Giulia.Persistence.Store.close(path)
      end

      delete(hub)
    end)

    commit(hub, "app", @files)
    base = GitServer.start(hub, @token)
    start_supervised!({Sources, options(hub, remote_base: base)})
    %{hub: Map.put(hub, :private_base, base)}
  end

  defp token(text \\ @token) do
    {:ok, token} = Token.new(text)
    token
  end

  defp add(credential, name \\ "app") do
    Sources.put(name, %{"url" => "https://github.com/acme/app", "credential" => credential})
  end

  defp settled(state), do: wait_until(fn -> match?(%{state: ^state}, s = source("app")) && s end)

  defp credential(name) do
    {:ok, credentials} = Sources.credentials()
    Enum.find(credentials, &(&1.name == name))
  end

  defp request(method, path, body \\ nil) do
    conn = conn(method, "/api/projects/" <> path, body)

    conn =
      if body, do: Plug.Conn.put_req_header(conn, "content-type", "application/json"), else: conn

    Giulia.Daemon.Endpoint.call(conn, [])
  end

  # Every file below `dir` that holds the token.
  defp holding(dir) do
    for file <- Path.wildcard(dir <> "/**", match_dot: true),
        File.regular?(file),
        File.read!(file) =~ @token,
        do: Path.relative_to(file, dir)
  end

  test "a token gives access to a private repository", %{hub: hub} do
    assert :ok = Sources.put_credential("team", token())
    assert %{projects: [], last_use: nil} = credential("team")
    assert {:ok, %{credential: "team"}} = add("team")
    settled("up_to_date")
    assert File.exists?(Path.join(hub.root, "app/lib/a.ex"))
    assert %{projects: ["app"], last_use: %{result: "ok"}} = credential("team")
  end

  # Protects: GitHub's refusal is told apart from other failures, at once and
  # without a prompt, and a new token is tried without waiting.
  test "a missing or wrong token is access refused, and a new one is tried at once", %{hub: hub} do
    assert {:ok, _} = add(nil)
    assert settled("access_refused").error =~ "needs a token"
    assert File.ls!(hub.root) == []

    :ok = Sources.put_credential("team", token(@other))
    add("team")
    wait_until(fn -> source("app").error =~ "token is not valid" end)
    assert settled("access_refused")
    assert %{last_use: %{result: "refused"}} = credential("team")

    :ok = Sources.put_credential("team", token())
    settled("up_to_date")
    assert %{last_use: %{result: "ok"}} = credential("team")
  end

  test "a token in use cannot be deleted, and an unknown one not chosen" do
    assert {:error, {:invalid, _}} = add("team")
    :ok = Sources.put_credential("team", token())
    add("team")
    settled("up_to_date")
    assert {:error, {:conflict, message}} = Sources.delete_credential("team")
    assert message =~ "app"
    assert {:error, {:not_found, _}} = Sources.delete_credential("other")

    add(nil)
    assert :ok = Sources.delete_credential("team")
    assert {:ok, []} = Sources.credentials()
  end

  # Protects: a private project keeps its token's name over a restart, and the
  # token is read from the file again.
  test "a restart keeps the token of a project", %{hub: hub} do
    :ok = Sources.put_credential("team", token())
    add("team")
    settled("up_to_date")
    stop_supervised!(Sources)
    refute File.read!(hub.file) =~ @token

    newer = commit(hub, "app", %{"lib/c.ex" => "# c\n"})
    start_supervised!({Sources, options(hub, remote_base: "http://127.0.0.1:1/")})
    assert %{credential: "team"} = source("app")
    assert %{name: "team", projects: ["app"]} = credential("team")
    stop_supervised!(Sources)
    start_supervised!({Sources, options(hub, remote_base: hub.private_base)})
    wait_until(fn -> source("app").commit == newer end)
  end

  test "names and tokens outside the rules are refused, without repeating them" do
    for name <- ["", "A", "a b", "-a", "../x", String.duplicate("a", 41), nil],
        do: assert({:error, {:invalid, _}} = Sources.put_credential(name, token()))

    for text <-
          [nil, "", 1, "short", "has a space in the middle", @token <> "\n"] ++
            [String.duplicate("a", 1001)] do
      assert {:error, {:invalid, message}} = Token.new(text)
      refute message =~ @token
    end
  end

  describe "the token file" do
    test "is readable by its owner only and keeps the other tokens", %{hub: hub} do
      # A looser file left behind by an interrupted write is not reused.
      File.mkdir_p!(Path.dirname(hub.credentials))
      File.write!(hub.credentials <> ".tmp", "")
      File.chmod!(hub.credentials <> ".tmp", 0o666)

      :ok = Sources.put_credential("one", token())
      :ok = Sources.put_credential("two", token(@other))
      assert Bitwise.band(File.stat!(hub.credentials).mode, 0o777) == 0o600
      assert Credentials.names(hub.credentials) == {:ok, ["one", "two"]}
      assert {:ok, %Token{value: @token}} = Credentials.fetch(hub.credentials, "one")
      assert {:error, _} = Credentials.fetch(hub.credentials, "three")
    end

    # Protects: a decoding error carries the text that could not be decoded.
    test "when damaged is reported without its content, and kept", %{hub: hub} do
      File.mkdir_p!(Path.dirname(hub.credentials))

      for text <- [~s({"team": "#{@token}"), ~s(["#{@token}"]), ~s({"team": ["#{@token}"]})] do
        File.write!(hub.credentials, text)
        assert {:error, {:io, message}} = Sources.credentials()
        assert {:error, {:io, ^message}} = Sources.put_credential("team", token())
        refute message =~ @token
        assert File.read!(hub.credentials) == text
      end
    end
  end

  # The search the design asks for, over everything one token passes through.
  test "the token is in the token file and nowhere else", %{hub: hub} do
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)
    Giulia.Monitor.Store.subscribe()

    log =
      capture_log([level: :debug], fn ->
        body = Jason.encode!(%{token: @token})

        assert %{status: 204, resp_body: ""} =
                 request(:put, "credentials/team?token=#{@token}", body)

        # Clone, update and failure.
        add("team")
        settled("up_to_date")
        newer = commit(hub, "app", %{"lib/b.ex" => "# b\n"})
        Sources.update("app")
        wait_until(fn -> source("app").commit == newer end)
        GitServer.expect(@other)
        Sources.update("app")
        settled("access_refused")

        answers =
          for path <- ["credentials", "sources"], do: request(:get, path).resp_body

        refute Enum.any?(answers, &(&1 =~ @token))
        assert %{status: 409} = conn = request(:delete, "credentials/team")
        refute conn.resp_body =~ @token

        assert %{status: 422} =
                 conn = request(:put, "credentials/team", ~s({"tokn": "#{@token}"}))

        refute conn.resp_body =~ @token

        # A crash with the token in the message being handled, and a task
        # that dies while Git runs.
        catch_exit(GenServer.call(Sources, {:put_credential, {:no, :name}, token(), :extra}))
        wait_until(fn -> Process.whereis(Sources) != nil end)
      end)

    assert log =~ "terminating"
    refute log =~ @token
    assert holding(hub.dir) == ["data/git_credentials.json"]

    lines = GitServer.command_lines()
    assert Enum.any?(lines, &(&1 =~ "fetch"))
    refute Enum.any?(lines, &(&1 =~ @token))

    events =
      inspect(Giulia.Monitor.Store.history(50), limit: :infinity, printable_limit: :infinity)

    assert events =~ "/api/projects/credentials/team"
    refute events =~ @token
    refute inspect(token()) =~ @token
    refute inspect(:sys.get_state(Sources), limit: :infinity) =~ @token
  end

  # Protects: a server that sends Git to another host does not get the token.
  test "the password helper answers for the one host only" do
    helper = Application.app_dir(:giulia, "priv/git_askpass.sh")

    env = [
      {"GIULIA_GIT_SCHEME", "https"},
      {"GIULIA_GIT_HOST", "github.com"},
      {"GIULIA_GIT_TOKEN", @token}
    ]

    ask = fn question -> System.cmd("sh", [helper, question], env: env) end
    assert ask.("Password for 'https://x-access-token@github.com': ") == {@token <> "\n", 0}
    assert ask.("Username for 'https://github.com': ") == {"x-access-token\n", 0}

    for question <- [
          "Password for 'https://x-access-token@example.org': ",
          "Password for 'http://x-access-token@github.com': ",
          "Password for 'https://x-access-token@github.com.example.org': ",
          ""
        ],
        do: assert(ask.(question) == {"", 1})
  end

  describe "the REST answers" do
    test "list names, uses and results" do
      assert %{status: 204} = request(:put, "credentials/team", Jason.encode!(%{token: @token}))
      body = Jason.decode!(request(:get, "credentials").resp_body)

      assert body == %{
               "count" => 1,
               "credentials" => [%{"name" => "team", "projects" => [], "last_use" => nil}]
             }

      assert %{status: 204} = request(:delete, "credentials/team")
      assert %{status: 404} = request(:delete, "credentials/team")
      assert %{status: 422} = request(:put, "credentials/Team", Jason.encode!(%{token: @token}))
      assert %{status: 422} = request(:put, "credentials/team", ~s({"token": "short"}))
    end

    test "are refused where the worker manages no projects" do
      set_env("GIULIA_MANAGED_PROJECTS", "false")
      body = Jason.encode!(%{token: @token})
      assert %{status: 403} = request(:get, "credentials")
      assert %{status: 403} = request(:put, "credentials/team", body)
      assert %{status: 403} = request(:delete, "credentials/team")
    end

    # Protects: a page of another site cannot replace a token.
    test "refuse another site" do
      for method <- [:put, :delete] do
        conn = conn(method, "/api/projects/credentials/team", nil)
        conn = Plug.Conn.put_req_header(conn, "origin", "https://example.org")
        assert Giulia.Daemon.Endpoint.call(conn, []).status == 403
      end
    end

    # Protects: malformed JSON is refused before the router sees it, by an
    # error whose message must not show the body.
    test "do not repeat a body that cannot be decoded" do
      error = catch_error(request(:put, "credentials/team", ~s({"token": "#{@token}")))
      refute Exception.message(Map.get(error, :reason, error)) =~ @token
    end

    test "the routes are in neither discovery nor MCP" do
      skills = Giulia.Daemon.Endpoint.call(conn(:get, "/api/discovery/skills", nil), []).resp_body
      refute skills =~ "projects/credentials"
      refute inspect(Giulia.MCP.ToolSchema.all_tools(), limit: :infinity) =~ "credentials"
    end
  end

  describe "the page" do
    setup do
      start_supervised!({@endpoint, @endpoint.start_options(server: false)})
      {:ok, view, _html} = live(build_conn(), "/ui/projects")
      # A notice of the worker restarts the page's read, so one is not enough.
      wait_until(fn -> has_element?(view, "#token-form") end)
      %{view: view}
    end

    defp store(view, name, text) do
      view |> element("#token-form") |> render_submit(%{"name" => name, "token" => text})
      render_async(view, 5_000)
    end

    test "stores a token, gives it to a project, and never shows it", %{view: view, hub: hub} do
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)

      log =
        capture_log([level: :debug], fn ->
          html = store(view, "team", @token)
          assert html =~ "token team stored"
          refute html =~ @token

          view
          |> element("#add-form")
          |> render_submit(%{
            "name" => "app",
            "url" => "https://github.com/acme/app",
            "credential" => "team"
          })

          wait_until(fn -> render(view) =~ "up to date" end)
        end)

      # The log shows the event, with the value left out.
      assert log =~ "store_token"
      refute log =~ @token
      refute render(view) =~ @token
      refute inspect(:sys.get_state(view.pid), limit: :infinity) =~ @token
      refute get(build_conn(), "/ui/projects").resp_body =~ @token
      assert holding(hub.dir) == ["data/git_credentials.json"]
      assert view |> element("#token-team") |> render() =~ "worked"
      assert view |> element("#token-team button") |> render() =~ "disabled"
    end

    # Protects: the typed value does not stay in the browser's field.
    test "the token field is replaced after every use", %{view: view} do
      assert has_element?(view, "#token-field-0[type=password]")
      assert store(view, "team", "short") =~ "20 to 1000 characters"
      assert has_element?(view, "#token-field-1[type=password]")
      store(view, "team", @token)
      assert has_element?(view, "#token-field-2")
      refute view |> element("#token-field-2") |> render() =~ "value="
    end

    test "changes the token of a project, and keeps its branch", %{view: view} do
      :ok = Sources.put_credential("team", token())

      Sources.put("app", %{"url" => "https://github.com/acme/app", "branch" => "main"})
      settled("access_refused")
      wait_until(fn -> render(view) =~ "access refused" end)

      view |> element("#credential-app") |> render_change(%{"credential" => "team"})
      wait_until(fn -> render(view) =~ "up to date" end)
      assert %{branch: "main", credential: "team"} = source("app")
    end

    test "deletes an unused token and warns beside the field", %{view: view} do
      assert view |> element("#panel-tokens") |> render() =~ "not encrypted"
      store(view, "team", @token)
      wait_until(fn -> has_element?(view, "#token-team") end)
      view |> element("#token-team button") |> render_click()
      wait_until(fn -> not has_element?(view, "#token-team") end)
      assert {:ok, []} = Sources.credentials()
    end
  end
end
