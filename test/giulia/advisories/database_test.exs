Code.require_file("../../support/osv_dump.exs", __DIR__)

defmodule Giulia.Advisories.DatabaseTest do
  @moduledoc "The dump is replaced only by a good one, and its age survives a restart."
  use ExUnit.Case, async: true

  import Giulia.Test.OsvDump

  alias Giulia.Advisories.{Database, Dump}

  @moduletag :tmp_dir
  @moduletag capture_log: true

  # Answers with what the agent holds and reports each request to the test.
  defmodule Server do
    @moduledoc false
    import Plug.Conn

    def init(options), do: options

    def call(conn, %{agent: agent, test: test}) do
      %{status: status, body: body, etag: etag} = Agent.get(agent, & &1)
      asked = conn |> get_req_header("if-none-match") |> List.first()
      status = if status == 200 and asked == etag, do: 304, else: status
      send(test, {:request, asked, status})

      conn
      |> put_resp_header("etag", etag)
      |> put_resp_header("last-modified", "Sat, 26 Dec 2026 23:03:40 GMT")
      |> send_resp(status, if(status == 200, do: body, else: ""))
    end
  end

  setup %{tmp_dir: dir} do
    agent = start_supervised!({Agent, fn -> %{status: 200, body: "", etag: ~s("0")} end})
    plug = {Server, %{agent: agent, test: self()}}
    server = start_supervised!({Bandit, plug: plug, port: 0, ip: :loopback, startup_log: false})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    name = :"advisories_#{System.unique_integer([:positive])}"

    on_exit(fn ->
      :persistent_term.erase({name, :dump})
      :persistent_term.erase({name, :status})
    end)

    %{
      agent: agent,
      name: name,
      options: [name: name, folder: Path.join(dir, "advisories"), url: "http://localhost:#{port}"]
    }
  end

  defp serve(context, answer), do: Agent.update(context.agent, &Map.merge(&1, Map.new(answer)))

  defp dump(count),
    do: zip(for n <- 1..count, do: record("A-#{n}", "p#{n}", [%{"introduced" => "0"}]))

  defp start(context), do: start_supervised!({Database, context.options})
  defp stop, do: :ok = stop_supervised(Database)

  # The state is asked for after the request, so the refresh has finished.
  defp refreshed(pid) do
    assert_receive {:request, asked, status}, 5_000
    _ = :sys.get_state(pid)
    {asked, status}
  end

  defp refresh(pid) do
    send(pid, :refresh)
    refreshed(pid)
  end

  defp flush do
    receive do
      {:request, _, _} -> flush()
    after
      0 -> :ok
    end
  end

  defp check_file(context),
    do: context.options[:folder] |> Path.join("hex.json") |> File.read!() |> Jason.decode!()

  defp rewrite_check(context, change) do
    file = Path.join(context.options[:folder], "hex.json")
    File.write!(file, file |> File.read!() |> Jason.decode!() |> change.() |> Jason.encode!())
  end

  test "downloads, stores and publishes the dump", context do
    serve(context, body: dump(3), etag: ~s("one"))
    assert refreshed(start(context)) == {nil, 200}

    assert {:ok, current} = Database.current(context.name)
    assert %{records: 3, failure: nil, dump_date: "Sat, 26 Dec 2026 23:03:40 GMT"} = current
    assert Map.has_key?(current.index, "p1")
    refute Database.stale?(current)
    assert Enum.sort(File.ls!(context.options[:folder])) == ["hex.json", "hex.zip"]
  end

  test "a restart keeps the dump, its ETag and the time of the check", context do
    serve(context, body: dump(3), etag: ~s("one"))
    refreshed(start(context))
    {:ok, before} = Database.current(context.name)
    stop()

    pid = start(context)
    _ = :sys.get_state(pid)
    assert Database.current(context.name) == {:ok, before}
    refute_receive {:request, _, _}, 200

    old = DateTime.add(DateTime.utc_now(), -49, :hour)
    stop()
    rewrite_check(context, &Map.put(&1, "checked_at", DateTime.to_iso8601(old)))
    serve(context, status: 500)
    assert refreshed(start(context)) == {~s("one"), 500}
    assert {:ok, current} = Database.current(context.name)
    assert Database.stale?(current)
    assert current.failure.reason =~ "500"
  end

  test "an unchanged dump (304) renews the time of the check", context do
    serve(context, body: dump(3), etag: ~s("one"))
    pid = start(context)
    refreshed(pid)
    {:ok, first} = Database.current(context.name)

    assert refresh(pid) == {~s("one"), 304}
    {:ok, second} = Database.current(context.name)
    assert DateTime.after?(second.checked_at, first.checked_at)
    assert second.index == first.index

    assert check_file(context)["checked_at"] == DateTime.to_iso8601(second.checked_at)
  end

  test "a bad dump is not used, is no successful check, and the present one stays", context do
    good = dump(10)
    serve(context, body: good, etag: ~s("one"))
    pid = start(context)
    refreshed(pid)
    {:ok, first} = Database.current(context.name)
    stored = check_file(context)

    for {body, reason} <- [
          {"", "zip"},
          {binary_part(good, 0, div(byte_size(good), 2)), "zip"},
          {zip_files([{"A.json", "{"}]), "A.json"},
          {zip_files([{"A.json", "{}"}]), "A.json"},
          {zip([record("A", "p", [], %{"affected" => []})]), "no advisory"},
          {dump(7), "7 records, the present one 10"}
        ] do
      serve(context, body: body, etag: ~s("bad"))
      # The ETag asked with is still that of the dump in use.
      assert {~s("one"), 200} = refresh(pid)
      assert {:ok, current} = Database.current(context.name)
      assert current.failure.reason =~ reason
      assert Map.delete(current, :failure) == Map.delete(first, :failure)
      assert File.read!(Path.join(context.options[:folder], "hex.zip")) == good
      assert Map.delete(check_file(context), "failure") == Map.delete(stored, "failure")
    end
  end

  test "dumps refused for 48 hours turn clean into unknown", context do
    %{tmp_dir: dir} = context
    File.write!(Path.join(dir, "mix.lock"), ~s|%{"b": {:hex, :b, "1.0.0", "aa", [:mix], []}}|)
    File.write!(Path.join(dir, "mix.exs"), "defmodule M do\n  def project, do: [app: :m]\nend\n")

    serve(context, body: dump(10), etag: ~s("one"))
    pid = start(context)
    refreshed(pid)
    {:ok, %{checked_at: checked_at}} = Database.current(context.name)
    serve(context, body: dump(7), etag: ~s("small"))
    for _ <- 1..3, do: assert({_, 200} = refresh(pid))

    audit = fn hours ->
      Giulia.Advisories.audit(
        dir,
        Database.current(context.name),
        DateTime.add(checked_at, hours, :hour)
      )
    end

    assert %{status: "clean", reasons: []} = audit.(48)
    assert %{status: "unknown", reasons: [%{reason: "stale_database"}]} = audit = audit.(49)

    assert %{refused: %{etag: ~s("small"), records: 7, present_records: 10}, at: %DateTime{}} =
             audit.database.last_failure
  end

  describe "a dump refused for its number of records" do
    setup context do
      serve(context, body: dump(10), etag: ~s("one"))
      pid = start(context)
      refreshed(pid)
      serve(context, body: dump(3), etag: ~s("small"))
      refresh(pid)
      %{pid: pid}
    end

    test "is still reported after a restart", context do
      {:ok, before} = Database.current(context.name)
      stop()
      serve(context, status: 200)
      assert {~s("one"), 200} = refreshed(start(context))
      assert {:ok, current} = Database.current(context.name)
      assert %{etag: ~s("small"), sha256: sha256} = current.failure.refused
      assert sha256 == before.failure.refused.sha256
      assert check_file(context)["failure"]["refused"]["records"] == 3
    end

    test "is put in use from its saved file when accepted by its ETag, and only then", context do
      {:ok, %{failure: %{refused: refused}}} = Database.current(context.name)
      assert {:error, {:conflict, _}} = Database.accept(context.name, ~s("other"))
      assert {:ok, %{records: 10, accepted: nil}} = Database.current(context.name)

      # The server has another dump by now; the saved one is meant.
      serve(context, body: dump(2), etag: ~s("smaller"))
      flush()

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, current} = Database.accept(context.name, ~s("small"))
          assert %{records: 3, failure: nil, accepted: accepted} = current
          assert %{records: 3, previous_records: 10, at: %DateTime{}} = accepted
          assert current.checked_at == refused.at
          assert Map.has_key?(current.index, "p3") and not Map.has_key?(current.index, "p4")
        end)

      assert log =~ ~s("small" was accepted by hand: 3 records instead of 10)
      refute_received {:request, _, _}
      assert check_file(context)["etag"] == ~s("small")
      assert Enum.sort(File.ls!(context.options[:folder])) == ["hex.json", "hex.zip"]
      assert {:error, {:conflict, _}} = Database.accept(context.name, ~s("small"))
    end

    test "stays marked as accepted by hand until another dump is taken", context do
      {:ok, %{accepted: accepted}} = Database.accept(context.name, ~s("small"))
      flush()
      assert {~s("small"), 304} = refresh(context.pid)
      assert {:ok, %{accepted: ^accepted}} = Database.current(context.name)

      stop()
      pid = start(context)
      _ = :sys.get_state(pid)
      assert {:ok, %{accepted: ^accepted, records: 3}} = Database.current(context.name)

      serve(context, body: dump(4), etag: ~s("next"))
      refresh(pid)
      assert {:ok, %{accepted: nil, records: 4}} = Database.current(context.name)
    end

    test "is checked in full again: a changed file is not used", context do
      file = Path.join(context.options[:folder], "hex.refused.zip")

      for content <- ["damaged", dump(9)] do
        File.write!(file, content)
        assert {:error, {:io, reason}} = Database.accept(context.name, ~s("small"))
        assert reason =~ "not the dump that was refused"
      end

      File.rm!(file)
      assert {:error, {:io, reason}} = Database.accept(context.name, ~s("small"))
      assert reason =~ "no such file"
      assert {:ok, %{records: 10, accepted: nil}} = Database.current(context.name)
    end

    test "has to be readable even when it is the file that was refused", context do
      stop()
      File.write!(Path.join(context.options[:folder], "hex.refused.zip"), "damaged")
      hash = :sha256 |> :crypto.hash("damaged") |> Base.encode16(case: :lower)
      rewrite_check(context, &put_in(&1, ["failure", "refused", "sha256"], hash))
      serve(context, status: 503)
      refreshed(start(context))

      assert {:error, {:io, reason}} = Database.accept(context.name, ~s("small"))
      assert reason =~ "not a readable zip file"
      assert {:ok, %{records: 10, accepted: nil}} = Database.current(context.name)
    end

    test "can still be accepted after another failure, not after a good dump", context do
      serve(context, status: 503)
      refresh(context.pid)
      {:ok, %{failure: failure}} = Database.current(context.name)
      assert %{reason: "the server answered 503", refused: %{etag: ~s("small")}} = failure

      serve(context, status: 200, body: dump(11), etag: ~s("good"))
      refresh(context.pid)
      assert {:error, {:conflict, _}} = Database.accept(context.name, ~s("small"))
      refute File.exists?(Path.join(context.options[:folder], "hex.refused.zip"))
    end

    test "leaves the limit as it is for the next one", context do
      {:ok, _} = Database.accept(context.name, ~s("small"))
      serve(context, body: dump(2), etag: ~s("smaller"))
      refresh(context.pid)
      assert {:ok, %{records: 3, failure: failure}} = Database.current(context.name)
      assert failure.refused.records == 2
    end
  end

  test "a dump with slightly fewer records is accepted and clears the failure", context do
    serve(context, body: dump(10), etag: ~s("one"))
    pid = start(context)
    refreshed(pid)
    serve(context, status: 503)
    refresh(pid)

    assert {:ok, %{failure: %{reason: "the server answered 503"}}} =
             Database.current(context.name)

    serve(context, status: 200, body: dump(8), etag: ~s("two"))
    refresh(pid)
    assert {:ok, %{records: 8, failure: nil}} = Database.current(context.name)
  end

  test "without a dump there is no database, with the reason", context do
    serve(context, status: 404)
    refreshed(start(context))
    assert {:error, %{reason: "the server answered 404"}} = Database.current(context.name)
    assert Database.current(:advisories_never_started) == {:error, nil}
  end

  test "a stored dump that is damaged is not used and is downloaded in full", context do
    serve(context, body: dump(3), etag: ~s("one"))
    refreshed(start(context))
    stop()
    File.write!(Path.join(context.options[:folder], "hex.zip"), "damaged")

    assert refreshed(start(context)) == {nil, 200}
    assert {:ok, %{records: 3, failure: nil}} = Database.current(context.name)
  end

  test "stale from just over 48 hours after the last successful check" do
    now = ~U[2026-12-28 12:00:00Z]
    checked = fn seconds -> %{checked_at: DateTime.add(now, -seconds)} end

    refute Database.stale?(checked.(48 * 3600), now)
    assert Database.stale?(checked.(48 * 3600 + 1), now)
    assert Database.stale?(%{checked_at: nil}, now)
  end

  test "the records of other ecosystems are not in the index" do
    npm = entry("left", %{"versions" => ["1.0.0"]}, "npm")

    mixed =
      record("A", "right", [], %{"affected" => [npm, entry("right", %{"versions" => ["1.0.0"]})]})

    assert {:ok, %{index: index}} = Dump.parse(zip([mixed]))
    assert Map.keys(index) == ["right"]
  end
end
