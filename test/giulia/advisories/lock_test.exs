Code.require_file("../../support/osv_dump.exs", __DIR__)

defmodule Giulia.Advisories.LockTest do
  @moduledoc "Lock files are read as data, and only public Hex packages are matched."
  use ExUnit.Case, async: true

  import Giulia.Test.OsvDump, only: [index: 1, record: 3]

  alias Giulia.Advisories
  alias Giulia.Advisories.Lock

  @moduletag :tmp_dir

  defp lock(dir, text, name \\ "mix.lock") do
    file = Path.join(dir, name)
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, text)
    Lock.read(dir)
  end

  defp hex(app, package, version, repository),
    do:
      ~s|"#{app}": {:hex, :#{package}, "#{version}", "aa", [:mix], [], #{inspect(repository)}, "bb"}|

  test "reads the elements of a Hex entry", %{tmp_dir: dir} do
    text = """
    %{
      "jason": {:hex, :jason, "1.4.4", "aa", [:mix], [{:decimal, "~> 1.0 or ~> 2.0", [hex: :decimal, repo: "hexpm", optional: true]}, {:web, "~> 1.0", [hex: :web_fork, repo: "hexpm", optional: false]}], "hexpm", "bb"},
    }
    """

    assert {:ok, [entry]} = lock(dir, text)

    assert entry == %{
             source: :hex,
             app: "jason",
             package: "jason",
             version: "1.4.4",
             repository: "hexpm",
             lock: "mix.lock",
             dependencies: [
               %{app: "decimal", package: "decimal", optional: true},
               %{app: "web", package: "web_fork", optional: false}
             ]
           }
  end

  test "an entry of an old lock file without a repository is a public package", %{tmp_dir: dir} do
    assert {:ok, [entry]} = lock(dir, ~s|%{"plug": {:hex, :plug, "1.3.0", "aa", [:mix], []}}|)
    assert %{package: "plug", version: "1.3.0", repository: "hexpm"} = entry
    assert Lock.skip_reason(entry) == nil
  end

  test "code in a lock file is refused and not run", %{tmp_dir: dir} do
    marker = Path.join(dir, "ran")

    for code <- [
          ~s|%{"a": File.write!(#{inspect(marker)}, "x")}|,
          ~s|File.write!(#{inspect(marker)}, "x")\n%{}|,
          ~s|%{"a": {:hex, :a, "\#{File.write!(#{inspect(marker)}, "x")}", "aa", [:mix], []}}|,
          ~s|%{"a": some_variable}|
        ] do
      assert {:error, {:unreadable_lock, _}} = lock(dir, code)
      refute File.exists?(marker)
    end
  end

  test "names in a lock file do not become atoms", %{tmp_dir: dir} do
    name = "advisory_lock_atom_#{System.unique_integer([:positive])}"
    assert {:ok, [%{app: ^name}]} = lock(dir, "%{#{hex(name, name, "1.0.0", "hexpm")}}")
    assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
  end

  test "a missing lock file and an empty lock are different answers", %{tmp_dir: dir} do
    assert Lock.read(dir) == {:error, :no_lock}
    assert lock(dir, "%{\n}\n") == {:ok, []}
  end

  test "a file that is no lock is unreadable, with the reason", %{tmp_dir: dir} do
    for {text, reason} <- [
          {"", "something other than literal values"},
          {"[]", "not a map"},
          {"%{\n<<<<<<< HEAD\n", "syntax error"},
          {~s|%{"a": 1}|, ~s|unexpected entry "a"|},
          {~s|%{"a": {:hex, :a}}|, ~s|unexpected entry "a"|}
        ] do
      assert {:error, {:unreadable_lock, "mix.lock: " <> message}} = lock(dir, text)
      assert message =~ reason
    end
  end

  test "lock files of umbrella applications are read too", %{tmp_dir: dir} do
    lock(dir, "%{#{hex("a", "a", "1.0.0", "hexpm")}}")

    assert {:ok, [%{app: "a", lock: "mix.lock"}, %{app: "b", lock: "apps/web/mix.lock"}]} =
             lock(dir, "%{#{hex("b", "b", "2.0.0", "hexpm")}}", "apps/web/mix.lock")
  end

  describe "matching the entries" do
    setup do
      %{index: index([record("A", "leaky", [%{"introduced" => "0"}])])}
    end

    test "reports a public package and skips the same one from elsewhere", context do
      %{tmp_dir: dir, index: index} = context
      public = hex("leaky", "leaky", "1.0.0", "hexpm")

      assert {:ok, entries} = lock(dir, "%{#{public}}")
      assert %{checked: 1, skipped: [], findings: [finding]} = Advisories.check(entries, index)
      assert %{app: "leaky", package: "leaky", version: "1.0.0", lock: "mix.lock"} = finding

      for {entry, reason} <- [
            {hex("leaky", "leaky", "1.0.0", "hexpm:acme"), :private_organisation},
            {hex("leaky", "leaky", "1.0.0", "mirror"), :other_repository},
            {~s|"leaky": {:git, "https://example.com/leaky.git", "abc", []}|, :git},
            {~s|"leaky": {:svn, "x"}|, :other_source}
          ] do
        assert {:ok, entries} = lock(dir, "%{#{entry}}")
        assert %{checked: 0, findings: [], skipped: [skipped]} = Advisories.check(entries, index)
        assert %{app: "leaky", reason: ^reason, lock: "mix.lock"} = skipped
      end
    end

    test "goes by the package name, not by the application", %{tmp_dir: dir, index: index} do
      assert {:ok, entries} = lock(dir, "%{#{hex("app", "leaky", "1.0.0", "hexpm")}}")
      assert %{findings: [%{app: "app", package: "leaky"}]} = Advisories.check(entries, index)

      assert {:ok, entries} = lock(dir, "%{#{hex("leaky", "fork", "1.0.0", "hexpm")}}")
      assert %{checked: 1, findings: []} = Advisories.check(entries, index)
    end
  end
end
