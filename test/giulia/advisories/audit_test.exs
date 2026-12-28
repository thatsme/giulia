Code.require_file("../../support/audited_project.exs", __DIR__)

defmodule Giulia.Advisories.AuditTest do
  @moduledoc "The status of a project never claims more than what was checked."
  use ExUnit.Case, async: true

  import Giulia.Test.{AuditedProject, OsvDump}

  alias Giulia.Advisories

  @moduletag :tmp_dir
  @now ~U[2026-12-28 12:00:00Z]

  defp current(records, hours \\ 1) do
    {:ok,
     %{
       index: index(records),
       records: length(records),
       checked_at: DateTime.add(@now, -hours, :hour),
       dump_date: nil,
       accepted: nil,
       failure: nil
     }}
  end

  defp audit(dir, database \\ current(records())), do: Advisories.audit(dir, database, @now)
  defp reasons(audit), do: Enum.map(audit.reasons, & &1.reason)

  # An advisory for `leaky` that nothing can settle.
  defp unreadable, do: record("EEF-2", "leaky", [], %{"affected" => [entry("leaky", %{})]})

  test "a full check without a match is clean", %{tmp_dir: dir} do
    write(dir, "clean", "full")
    assert %{status: "clean", coverage: "full", reasons: [], packages_checked: 1} = audit(dir)
  end

  test "clean says that its coverage is partial when a package was skipped", %{tmp_dir: dir} do
    write(dir, "clean", "partial")
    assert %{status: "clean", coverage: "partial", reasons: []} = audit = audit(dir)
    assert [%{app: "forked", reason: :git}] = audit.skipped
  end

  test "a match is vulnerable, with what a developer needs", %{tmp_dir: dir} do
    write(dir, "vulnerable", "full")
    assert %{status: "vulnerable", reasons: [], vulnerabilities: [found]} = audit(dir)

    assert %{app: "leaky", version: "1.0.0", ids: ["EEF-1"], fixed_in: ["1.5.0"]} = found
    assert found.severity.rating == "critical"
  end

  test "a match stays vulnerable with stale data and undetermined advisories", %{tmp_dir: dir} do
    write(dir, "vulnerable", "full")
    audit = audit(dir, current([unreadable() | records()], 49))

    assert audit.status == "vulnerable"
    assert reasons(audit) == ["stale_database", "undetermined_advisory"]
    assert [%{ids: ["EEF-1"]}] = audit.vulnerabilities
    assert [%{ids: ["EEF-2"]}] = audit.undetermined
  end

  test "without a match the same reasons make it unknown", %{tmp_dir: dir} do
    write(dir, "clean", "full")
    assert %{status: "clean"} = audit(dir, current(records(), 48))

    stale = audit(dir, current(records(), 49))
    assert {stale.status, reasons(stale)} == {"unknown", ["stale_database"]}

    undetermined = audit(dir, current([unreadable() | records()]))
    assert {undetermined.status, reasons(undetermined)} == {"unknown", ["undetermined_advisory"]}
  end

  test "without a database or a lock file nothing is clean", %{tmp_dir: dir} do
    write(dir, "clean", "full")
    failure = %{at: @now, reason: "the server answered 503", refused: nil}

    assert %{status: "unknown", coverage: "partial", packages_checked: 0} =
             audit = audit(dir, {:error, failure})

    assert [%{reason: "no_database", detail: "the server answered 503"}] = audit.reasons
    assert audit.database == %{available: false, last_failure: failure}
    assert ["no_database"] = dir |> audit({:error, nil}) |> reasons()

    write_lock(dir, "System.halt()")
    audit = audit(dir)
    assert {audit.status, audit.coverage} == {"unknown", "partial"}
    assert [%{reason: "unreadable_lock", detail: "mix.lock: " <> _}] = audit.reasons

    File.rm!(Path.join(dir, "mix.lock"))
    assert %{status: "unknown", reasons: [%{reason: "no_lock"}]} = audit(dir)
  end

  test "path dependencies and an unread mix.exs make the coverage partial", %{tmp_dir: dir} do
    write(dir, "clean", "full")
    write_mix(dir, ~s|[{:local, path: "../local"}]|)
    assert %{status: "clean", coverage: "partial", skipped: [skipped]} = audit(dir)
    assert skipped == %{app: "local", path: "../local", file: "mix.exs", reason: :path}

    write_mix(dir, "Enum.map([], & &1)")
    assert %{status: "clean", coverage: "partial", skipped: []} = audit = audit(dir)

    assert audit.unread_mix_files ==
             [%{file: "mix.exs", reason: "the dependency list is computed"}]
  end

  test "a lock file of a nested project is read with the mix.exs beside it", %{tmp_dir: dir} do
    write(dir, "clean", "full")
    nested = Path.join(dir, "apps/tool")
    write_mix(nested, ~s|[{:user, "~> 1.0"}, {:local, path: "../../../local"}]|)

    write_lock(nested, """
    %{"leaky": {:hex, :leaky, "1.0.0", "aa", [:mix], [], "hexpm", "bb"},
      "user": {:hex, :user, "1.0.0", "aa", [:mix], [{:leaky, "~> 1.0", [hex: :leaky]}], "hexpm", "bb"}}
    """)

    assert %{coverage: "partial", vulnerabilities: [found], skipped: [skipped]} = audit(dir)
    assert %{app: "local", file: "apps/tool/mix.exs", reason: :path} = skipped
    assert found.lock == "apps/tool/mix.lock"
    assert found.required_by.paths == [%{path: ["user", "leaky"], only: nil}]
    assert found.used_by.status == "unknown"
  end

  # Protects: a line without a finding never reads as "none" when something was
  # not checked, and its number is that of the audit.
  describe "summary/3" do
    defp line(dir, database \\ current(records())) do
      summary = Advisories.summary(dir, database, @now)
      audit = audit(dir, database)
      assert {summary.status, summary.coverage} == {audit.status, audit.coverage}
      summary.text
    end

    test "counts what the audit lists", %{tmp_dir: dir} do
      write(dir, "vulnerable", "full")
      assert line(dir) == "1 known vulnerability in 1 of 1 package"

      events = [%{"introduced" => "0"}]
      two = current(records() ++ [record("EEF-3", "leaky", events)])
      assert line(dir, two) == "2 known vulnerabilities in 1 of 1 package"

      write(dir, "clean", "full")
      assert line(dir) == "no known vulnerability in 1 package"
    end

    test "says what a partial answer leaves out", %{tmp_dir: dir} do
      for {packages, start} <- [{"clean", "no known"}, {"vulnerable", "1 known"}] do
        write(dir, packages, "partial")
        assert line(dir) =~ ~r/^#{start} .*; partial: 1 dependency not checked$/
      end

      write(dir, "clean", "full")
      write_mix(dir, "other_deps()")
      assert line(dir) =~ "; partial: 1 mix.exs not read in full"
    end

    test "gives the reason and no number when the status is unknown", %{tmp_dir: dir} do
      assert line(dir) =~ ~r/^unknown; the project has no mix.lock/
      write_lock(dir, "%{")
      assert line(dir) =~ ~r/^unknown; ./

      write(dir, "clean", "full")
      assert line(dir, {:error, nil}) == "unknown; this node has no advisory database"
      assert line(dir, current(records(), 49)) =~ ~r/^unknown; last successful check: 2026/

      assert line(dir, current([unreadable()])) ==
               "unknown; 1 advisory may affect a locked version"

      write(dir, "vulnerable", "full")
      assert line(dir, current(records(), 49)) =~ ~r/^1 known vulnerability .*; last successful/
    end
  end
end
