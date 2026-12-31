Code.require_file("../../support/github_stand_in.exs", __DIR__)

defmodule Giulia.Projects.SourcesTest do
  @moduledoc """
  Project sources end to end, against local repositories: a listed project is
  cloned, followed and scanned; nothing that was not cloned here is touched.
  """
  use ExUnit.Case, async: false

  import Giulia.Test.GitHubStandIn, except: [new: 0]

  alias Giulia.Context.Indexer
  alias Giulia.Projects.Sources
  alias Giulia.Test.GitHubStandIn

  @moduletag capture_log: true

  @files %{"GIULIA.md" => "# fixture\n", "lib/a.ex" => "defmodule Src.A do\nend\n"}

  setup do
    enable()
    hub = GitHubStandIn.new()

    on_exit(fn ->
      for name <- File.ls!(hub.root), path = Path.join(hub.root, name) do
        wait_until(fn -> Indexer.forget(path) == :ok end)
        Giulia.Persistence.Writer.flush_now(path)
        Giulia.Persistence.Store.close(path)
      end

      delete(hub)
    end)

    %{hub: hub}
  end

  defp start(hub, extra \\ []), do: start_supervised!({Sources, options(hub, extra)})

  defp url(name), do: "https://github.com/acme/#{name}"
  defp add(name, fields \\ %{}), do: Sources.put(name, Map.merge(%{"url" => url(name)}, fields))

  defp settled(name, state \\ "up_to_date"),
    do: wait_until(fn -> match?(%{state: ^state}, s = source(name)) && s end)

  defp update(name) do
    before = source(name).last_update
    {:ok, _} = Sources.update(name)
    wait_until(fn -> source(name).last_update != before end)
    settled(name)
  end

  defp scans(path), do: length(Indexer.scan_history(path))
  defp read(hub, file), do: File.read!(Path.join(hub.root, file))

  test "a listed repository is cloned and scanned, and its new commits follow", %{hub: hub} do
    first = commit(hub, "app", @files)
    start(hub)
    assert {:ok, %{name: "app"}} = add("app")

    assert %{commit: ^first, analysable: true, error: nil, path: path} = settled("app")
    assert path == Path.join(hub.root, "app")
    wait_until(fn -> Indexer.status(path).file_count == 1 end)

    second = commit(hub, "app", %{"lib/b.ex" => "defmodule Src.B do\nend\n"})
    assert %{commit: ^second} = update("app")
    wait_until(fn -> Indexer.status(path).file_count == 2 end)
  end

  # Protects: an update every few minutes costs no scan when nothing changed.
  test "no scan starts when the commit did not change", %{hub: hub} do
    commit(hub, "app", @files)
    start(hub)
    add("app")
    path = settled("app").path
    count = scans(path)
    assert count > 0

    update("app")
    update("app")
    assert scans(path) == count
  end

  test "the same request twice is one entry and one clone", %{hub: hub} do
    commit(hub, "app", @files)
    start(hub)
    assert {:ok, _} = add("app")
    settled("app")
    assert {:ok, %{state: "up_to_date"}} = add("app")
    assert {:ok, [_only]} = Sources.list()
    assert File.ls!(hub.root) == ["app"]
  end

  # Protects: a force-push is followed, and local edits do not stop updates.
  test "rewritten history and local differences give way to the remote", %{hub: hub} do
    commit(hub, "app", @files)
    start(hub)
    add("app")
    settled("app")

    rewritten = commit(hub, "app", %{"lib/a.ex" => "# rewritten\n"}, args: ["--amend"])
    assert %{commit: ^rewritten} = update("app")
    assert read(hub, "app/lib/a.ex") == "# rewritten\n"

    File.write!(Path.join(hub.root, "app/lib/a.ex"), "# local\n")
    update("app")
    assert read(hub, "app/lib/a.ex") == "# rewritten\n"
  end

  # Protects: the branch shown is the one the files come from, also after the
  # repository changes its default branch, and after a restart.
  test "the name of the default branch is known and kept up to date", %{hub: hub} do
    commit(hub, "app", @files)
    start(hub)
    assert {:ok, %{followed_branch: nil}} = add("app")
    assert settled("app").followed_branch == "main"

    git!(remote(hub, "app"), ["checkout", "-q", "-b", "trunk/new"])
    assert update("app").followed_branch == "trunk/new"

    stop_supervised!(Sources)
    git!(remote(hub, "app"), ["checkout", "-q", "--detach"])
    start(hub)
    assert source("app").followed_branch == "trunk/new"
    settled("app")
    assert %{followed_branch: nil, error: nil} = source("app")
  end

  # Protects: a Git command killed with the daemon leaves its lock files, which
  # would make every later update fail.
  test "lock files of a dead Git command do not stop updates", %{hub: hub} do
    commit(hub, "app", @files)
    start(hub)
    add("app")
    settled("app")

    for lock <- ["index.lock", "refs/heads/main.lock"] do
      path = Path.join(hub.root, "app/.git/#{lock}")
      File.write!(path, "")
      File.touch!(path, System.os_time(:second) - 3600)
    end

    newer = commit(hub, "app", %{"lib/a.ex" => "# newer\n"})
    assert %{commit: ^newer} = update("app")
  end

  test "a branch is followed, and a changed branch takes effect", %{hub: hub} do
    commit(hub, "app", @files)
    git!(remote(hub, "app"), ["checkout", "-q", "-b", "next"])
    next = commit(hub, "app", %{"lib/next.ex" => "# next\n"})
    git!(remote(hub, "app"), ["checkout", "-q", "main"])
    start(hub)

    add("app")
    assert %{branch: nil, followed_branch: "main"} = settled("app")
    refute File.exists?(Path.join(hub.root, "app/lib/next.ex"))

    assert {:ok, _} = add("app", %{"branch" => "next"})
    wait_until(fn -> source("app").commit == next end)

    assert {:ok, _} = add("app", %{"branch" => "missing"})
    assert settled("app", "failed").error =~ "missing"
    assert File.exists?(Path.join(hub.root, "app/lib/next.ex"))
  end

  # Protects the source trees of a workstation: only clones made here change.
  test "a folder that is not listed is never touched, and cannot be added", %{hub: hub} do
    commit(hub, "app", @files)
    commit(hub, "mine", @files)
    mine = Path.join(hub.root, "mine")
    git!(hub.root, ["clone", "-q", "file://#{remote(hub, "mine")}", "mine"])
    File.write!(Path.join(mine, "lib/a.ex"), "# not committed\n")
    commit(hub, "mine", %{"lib/a.ex" => "# newer\n"})
    start(hub)

    assert {:error, {:conflict, _}} = add("mine")
    assert {:error, {:conflict, _}} = Sources.put("MINE", %{"url" => url("mine")})
    add("app")
    settled("app")
    update("app")

    assert read(hub, "mine/lib/a.ex") == "# not committed\n"
    assert {:error, {:not_found, _}} = Sources.update("mine")
    assert {:error, {:not_found, _}} = Sources.remove("mine", true)
    assert File.dir?(mine)
  end

  # Protects: being listed is not enough. A folder somebody put where a clone
  # failed or was deleted is theirs.
  test "a listed name whose folder was not cloned here is left alone", %{hub: hub} do
    start(hub)
    add("app")
    settled("app", "failed")

    commit(hub, "app", @files)
    git!(hub.root, ["clone", "-q", "file://#{remote(hub, "app")}", "app"])
    File.write!(Path.join(hub.root, "app/lib/a.ex"), "# mine\n")
    Sources.update("app")
    wait_until(fn -> source("app").error =~ "not a clone made by Giulia" end)

    assert {:error, {:conflict, _}} = Sources.remove("app", true)
    assert read(hub, "app/lib/a.ex") == "# mine\n"
    assert :ok = Sources.remove("app", false)
    assert read(hub, "app/lib/a.ex") == "# mine\n"
  end

  # Protects: a link under the projects root never leads an update or a
  # removal to another place.
  test "a symbolic link in place of the clone is not followed", %{hub: hub} do
    commit(hub, "app", @files)
    start(hub)
    add("app")
    settled("app")
    wait_until(fn -> Indexer.forget(Path.join(hub.root, "app")) == :ok end)

    elsewhere = Path.join(hub.dir, "elsewhere")
    File.rename!(Path.join(hub.root, "app"), elsewhere)
    File.write!(Path.join(elsewhere, "lib/a.ex"), "# elsewhere\n")
    File.ln_s!(elsewhere, Path.join(hub.root, "app"))

    Sources.update("app")
    settled("app", "failed")
    assert {:error, {:conflict, _}} = Sources.remove("app", true)
    assert File.read!(Path.join(elsewhere, "lib/a.ex")) == "# elsewhere\n"
  end

  test "an unreachable repository does not hold up the others", %{hub: hub} do
    commit(hub, "one", @files)
    commit(hub, "three", @files)
    start(hub)
    for name <- ["one", "two", "three"], do: add(name)

    settled("one")
    settled("three")
    failed = settled("two", "failed")
    assert failed.error != nil
    assert Enum.sort(File.ls!(hub.root)) == ["one", "three"]

    # The first failure doubles the five minutes.
    assert DateTime.diff(failed.next_update, DateTime.utc_now()) in 500..600

    commit(hub, "two", @files)
    update("two")
  end

  describe "a remote that accepts the connection and never answers" do
    setup do
      {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(socket)
      %{base: "http://127.0.0.1:#{port}/"}
    end

    # Protects: Git never hangs a project, and a clone that did not finish
    # leaves no folder.
    test "is given up after the time limit", %{hub: hub, base: base} do
      start(hub, remote_base: base, time_limit_s: 1)
      add("app")
      assert settled("app", "failed").error =~ "stopped after 1 s"
      assert File.ls!(hub.root) == []
    end

    test "no more than two run at once, and one in progress is not removed",
         %{hub: hub, base: base} do
      start(hub, remote_base: base, time_limit_s: 5)
      for name <- ["one", "two", "three"], do: add(name)
      {:ok, sources} = Sources.list()
      assert Enum.frequencies_by(sources, & &1.state) == %{"cloning" => 2, "waiting" => 1}
      assert {:error, {:conflict, _}} = Sources.remove("one", true)

      assert {:error, {:conflict, _}} = Sources.put("one", %{"url" => url("other")})
    end

    test "a clone cut short by a restart leaves no project folder, and is made again",
         %{hub: hub, base: base} do
      start(hub, remote_base: base, time_limit_s: 5)
      add("app")
      wait_until(fn -> File.ls!(hub.root) != [] end)
      stop_supervised!(Sources)
      refute File.exists?(Path.join(hub.root, "app"))

      commit(hub, "app", @files)
      start(hub)
      settled("app")
      assert File.ls!(hub.root) == ["app"]
    end
  end

  test "a restart restores the list, the commits and the schedule", %{hub: hub} do
    commit(hub, "app", @files)
    start(hub)
    add("app", %{"branch" => "main"})
    settled("app")
    stop_supervised!(Sources)

    newer = commit(hub, "app", %{"lib/a.ex" => "# newer\n"})
    start(hub)

    assert %{url: "https://github.com/acme/app.git", branch: "main", commit: "" <> _} =
             source("app")

    wait_until(fn -> source("app").commit == newer end)
  end

  # Protects: a list that cannot be read is reported, never written over.
  test "an unreadable list stops every operation and is kept", %{hub: hub} do
    File.mkdir_p!(Path.dirname(hub.file))
    File.write!(hub.file, "[{")
    start(hub)
    assert {:error, {:io, message}} = Sources.list()
    assert message =~ "project_sources.json"
    assert {:error, {:io, _}} = add("app")
    assert File.read!(hub.file) == "[{"
  end

  test "a repository without a project marker is kept but not scanned", %{hub: hub} do
    commit(hub, "notes", %{"README.md" => "x"})
    start(hub)
    add("notes")
    source = settled("notes")
    assert source.analysable == false
    assert "mix.exs" in source.accepted_markers
    assert scans(source.path) == 0
  end

  # Protects: the clone waits for a running scan instead of changing files
  # under it, and the scan it owes is not lost.
  test "files do not change while the project is scanned", %{hub: hub} do
    commit(hub, "app", @files)
    start(hub)
    add("app")
    path = settled("app").path

    knowledge = Process.whereis(Giulia.Knowledge.Store)
    :sys.suspend(knowledge)
    on_exit(fn -> :sys.resume(knowledge) end)
    assert Indexer.request_scan(path, force: true) == :scanning

    newer = commit(hub, "app", %{"lib/b.ex" => "defmodule Src.B do\nend\n"})
    Sources.update("app")
    Process.sleep(500)
    refute File.exists?(Path.join(path, "lib/b.ex"))

    :sys.resume(knowledge)
    wait_until(fn -> source("app").commit == newer end)
    wait_until(fn -> Indexer.status(path).file_count == 2 end)
  end

  describe "a saved list" do
    defp entry(name, fields \\ %{}),
      do: Map.merge(%{"name" => name, "url" => url(name)}, fields)

    defp saved do
      {:ok, views} = Sources.list()
      views |> Sources.saved() |> Jason.encode!() |> Jason.decode!()
    end

    # Protects: a list saved on one daemon gives the same projects on an empty
    # one, two branches of one repository included, and never holds a token.
    test "restores the projects on an empty daemon", %{hub: hub} do
      commit(hub, "app", @files)
      git!(remote(hub, "app"), ["branch", "next"])
      start(hub)
      {:ok, token} = Giulia.Projects.Token.new("github_pat_0123456789abcdef")
      :ok = Sources.put_credential("team", token)
      add("app", %{"credential" => "team"})
      {:ok, _} = Sources.put("app-next", %{"url" => url("app"), "branch" => "next"})
      settled("app")
      settled("app-next")
      saved = saved()
      refute inspect(saved) =~ "0123456789abcdef"

      stop_supervised!(Sources)
      File.rm_rf!(Path.dirname(hub.file))
      for name <- ["app", "app-next"], do: File.rm_rf!(Path.join(hub.root, name))
      start(hub)

      assert {:ok, report} = Sources.load(saved, false)
      assert %{added: ["app", "app-next"], skipped: [], refused: []} = report
      assert report.missing_tokens == ["team"]
      settled("app-next")
      assert settled("app", "failed").error =~ "no token named team"
      assert saved() == saved

      # The project waiting for its token starts as soon as that is stored.
      :ok = Sources.put_credential("team", token)
      settled("app")
    end

    # Protects: loading an old file never moves a listed project to another branch.
    test "changes no listed project", %{hub: hub} do
      commit(hub, "app", @files)
      start(hub)
      add("app")
      settled("app")

      list = %{"sources" => [entry("app", %{"branch" => "other"}), entry("APP")]}
      assert {:ok, %{added: [], skipped: ["app", "APP"], refused: []}} = Sources.load(list, false)
      assert %{branch: nil, state: "up_to_date"} = source("app")
    end

    test "with an entry that cannot be added still adds the others", %{hub: hub} do
      commit(hub, "app", @files)
      File.mkdir_p!(Path.join(hub.root, "mine"))
      start(hub)

      list = %{
        "sources" => [
          entry("mine"),
          entry("bad", %{"url" => "https://example.org/a/b"}),
          entry("../up"),
          %{"url" => url("app")},
          nil,
          entry("app"),
          entry("app", %{"branch" => "twice"})
        ]
      }

      assert {:ok, report} = Sources.load(list, false)
      assert %{added: ["app"], skipped: ["app"]} = report
      assert Enum.map(report.refused, & &1.name) == ["mine", "bad", "../up", nil, nil]
      assert hd(report.refused).error =~ "already exists"
      assert settled("app").branch == nil
      assert {:ok, [_only]} = Sources.list()
    end

    test "is only reported in a dry run", %{hub: hub} do
      start(hub)
      list = %{"sources" => [entry("app", %{"credential" => "team"})]}
      assert {:ok, %{added: ["app"], missing_tokens: ["team"]}} = Sources.load(list, true)
      assert {:ok, []} = Sources.list()
      refute File.exists?(hub.file)
    end

    test "that is none is refused, and an empty one adds nothing", %{hub: hub} do
      start(hub)

      for value <- [nil, [], "x", %{}, %{"sources" => nil}, %{"sources" => %{}}],
          do: assert({:error, {:invalid, _}} = Sources.load(value, false))

      assert {:ok, %{added: [], refused: []}} = Sources.load(%{"sources" => []}, false)
    end
  end

  describe "a paused project" do
    # What a compile leaves, for both nodes; the fixture has no mix.exs.
    defp compiled(path) do
      worker = Path.dirname(Indexer.giulia_build_path(path))
      folders = [worker, worker <> "-monitor", Indexer.giulia_deps_path(path)]
      on_exit(fn -> Enum.each(folders, &File.rm_rf!/1) end)
      Enum.each(folders, &File.mkdir_p!/1)
      folders
    end

    setup %{hub: hub} do
      first = commit(hub, "app", @files)
      start(hub, interval_ms: 200)
      add("app")
      path = settled("app").path
      wait_until(fn -> path in Giulia.Knowledge.Store.list_projects() end)
      %{path: path, first: first}
    end

    # Protects: the space is freed and stays free, the definition is kept, also
    # over a restart, and resuming brings the project back whole.
    test "has no files and is not updated until it is resumed",
         %{hub: hub, path: path, first: first} do
      folders = compiled(path)
      other = compiled(path <> "x")
      wait_until(fn -> match?({:ok, _}, Sources.pause("app")) end)
      assert %{state: "paused", next_update: nil, commit: nil, branch: nil} = source("app")
      refute Enum.any?([path | folders], &File.exists?/1)
      assert Enum.all?(other, &File.dir?/1)
      refute path in Giulia.Knowledge.Store.list_projects()

      assert {:error, {:conflict, message}} = Sources.update("app")
      assert message =~ "paused"
      assert {:ok, %{state: "paused"}} = add("app", %{"branch" => "main"})
      assert {:ok, %{state: "paused"}} = Sources.pause("app")
      Process.sleep(500)
      stop_supervised!(Sources)
      start(hub)
      Process.sleep(200)
      assert %{state: "paused", branch: "main"} = source("app")
      refute File.exists?(path)

      assert {:ok, _} = Sources.resume("app")
      assert settled("app").commit == first
      wait_until(fn -> path in Giulia.Knowledge.Store.list_projects() end)
      assert {:ok, _} = Sources.resume("app")
    end

    # Protects: files are not taken from under a compile, also of the other node.
    test "is not made while the project is compiled", %{path: path} do
      folders = compiled(path)
      lock = Indexer.compile_lock_path(path)
      on_exit(fn -> File.rm_rf!(lock) end)
      wait_until(fn -> not File.dir?(lock) and Indexer.status(path).status == :idle end)
      File.mkdir_p!(lock)
      File.write!(Path.join(lock, "owner"), "monitor@elsewhere 0")

      wait_until(fn -> source("app").state == "up_to_date" end)
      assert {:error, {:conflict, _}} = Sources.pause("app")
      assert {:error, {:conflict, _}} = Sources.remove("app", true)
      assert Enum.all?([path | folders], &File.dir?/1)
      assert path in Giulia.Knowledge.Store.list_projects()
    end

    test "stays paused in a saved list", %{path: path} do
      wait_until(fn -> match?({:ok, _}, Sources.pause("app")) end)
      saved = saved()
      assert %{"sources" => [%{"paused" => true}]} = saved
      :ok = Sources.remove("app", false)
      assert {:ok, %{added: ["app"]}} = Sources.load(saved, false)
      assert source("app").state == "paused"
      refute File.exists?(path)

      wrong = %{"sources" => [entry("b", %{"paused" => "yes"})]}
      assert {:ok, %{refused: [%{name: "b"}]}} = Sources.load(wrong, false)
    end

    test "must be a listed one whose folder was cloned here", %{hub: hub, path: path} do
      assert {:error, {:not_found, _}} = Sources.pause("none")
      assert {:error, {:not_found, _}} = Sources.resume("none")

      stop_supervised!(Sources)
      File.rm_rf!(Path.join(path, ".git"))
      start(hub)
      settled("app", "failed")
      assert {:error, {:conflict, _}} = Sources.pause("app")
      assert File.exists?(Path.join(path, "lib/a.ex"))
    end
  end

  describe "removal" do
    setup %{hub: hub} do
      commit(hub, "app", @files)
      start(hub)
      add("app")
      path = settled("app").path
      wait_until(fn -> path in Giulia.Knowledge.Store.list_projects() end)
      %{path: path}
    end

    test "keeps the files unless asked", %{path: path} do
      assert :ok = Sources.remove("app", false)
      assert {:ok, []} = Sources.list()
      assert File.exists?(Path.join(path, "lib/a.ex"))
      assert {:error, {:not_found, _}} = Sources.remove("app", false)
      assert {:error, {:conflict, _}} = add("app")
    end

    # Protects: a project removed with its files is gone from the answers too,
    # and its name can be used again, for another repository as well.
    test "with files deletes the clone and its index", %{hub: hub, path: path} do
      commit(hub, "other", @files)
      other = %{"url" => url("other")}
      assert {:error, {:conflict, _}} = Sources.put("app", other)

      folders = compiled(path)
      assert :ok = Sources.remove("app", true)
      refute Enum.any?([path | folders], &File.exists?/1)
      refute path in Giulia.Knowledge.Store.list_projects()
      assert Giulia.Context.Store.all_asts(path) == %{}

      assert {:ok, _} = Sources.put("app", other)
      settled("app")
      wait_until(fn -> path in Giulia.Knowledge.Store.list_projects() end)
    end
  end
end
