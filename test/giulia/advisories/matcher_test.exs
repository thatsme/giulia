Code.require_file("../../support/osv_dump.exs", __DIR__)

defmodule Giulia.Advisories.MatcherTest do
  @moduledoc "Which advisories affect a locked version, by the OSV rules."
  use ExUnit.Case, async: true

  import Giulia.Test.OsvDump

  alias Giulia.Advisories.Matcher

  @v4_high "CVSS:4.0/AV:N/AC:L/AT:N/PR:N/UI:N/VC:N/VI:N/VA:H/SC:N/SI:N/SA:N"
  @v3_critical "CVSS:3.1/AV:N/AC:L/PR:N/UI:N/S:U/C:H/I:H/A:H"

  defp introduced(v), do: %{"introduced" => v}
  defp fixed(v), do: %{"fixed" => v}
  defp last(v), do: %{"last_affected" => v}

  defp severity(vectors),
    do: %{"severity" => for(v <- vectors, do: %{"type" => "CVSS", "score" => v})}

  defp outcome(records, version) do
    case Matcher.match(index(List.wrap(records)), "pkg", version) do
      [] -> :unaffected
      [{outcome, _finding}] -> outcome
    end
  end

  defp outcomes(events, versions),
    do: for(v <- versions, do: outcome(record("A", "pkg", events), v))

  test "a range starts at introduced and ends before fixed" do
    assert outcomes([introduced("1.2.0"), fixed("1.4.0")], ["1.1.9", "1.2.0", "1.3.9", "1.4.0"]) ==
             [:unaffected, :affected, :affected, :unaffected]
  end

  test "introduced 0 holds every version, prereleases of 0.0.0 included" do
    assert outcomes([introduced("0"), fixed("1.0.0")], ["0.0.0-dev", "0.0.1", "1.0.0"]) ==
             [:affected, :affected, :unaffected]
  end

  test "last_affected is still affected, the next version is not" do
    assert outcomes([introduced("0"), last("1.4.0")], ["1.4.0", "1.4.1"]) ==
             [:affected, :unaffected]
  end

  test "a range without an end holds every later version" do
    assert outcomes([introduced("1.0.0")], ["0.9.0", "99.0.0"]) == [:unaffected, :affected]
  end

  test "several intervals in one range, in any order" do
    events = [introduced("2.0.0"), fixed("2.1.0"), introduced("1.0.0"), fixed("1.1.0")]

    assert outcomes(events, ["1.0.5", "1.5.0", "2.0.5", "2.1.0"]) ==
             [:affected, :unaffected, :affected, :unaffected]
  end

  test "a prerelease of the fixed version is before it" do
    assert outcomes([introduced("1.0.0-pre.6"), fixed("1.1.0")], [
             "1.0.0-pre.5",
             "1.0.0-pre.10",
             "1.1.0-rc.1"
           ]) == [:unaffected, :affected, :affected]
  end

  test "a listed version is affected even outside the ranges" do
    ranges = [%{"type" => "SEMVER", "events" => [introduced("2.0.0")]}]
    affected = entry("pkg", %{"ranges" => ranges, "versions" => ["1.0.0"]})
    record = record("A", "pkg", [], %{"affected" => [affected]})

    assert outcome(record, "1.0.0") == :affected
    assert outcome(record, "1.0.1") == :unaffected
  end

  test "another package, another ecosystem and an unknown package do not match" do
    other = entry("pkg", %{"versions" => ["1.0.0"]}, "npm")

    index =
      index([
        record("A", "real", [introduced("0")]),
        record("B", "x", [introduced("0")], %{"affected" => [other]})
      ])

    assert Matcher.match(index, "pkg", "1.0.0") == []
    assert Matcher.match(%{}, "pkg", "1.0.0") == []
    assert [{:affected, %{ids: ["A"]}}] = Matcher.match(index, "real", "1.0.0")
  end

  describe "bounds that are not versions" do
    test "3.0 leaves only 3.0.x undetermined" do
      assert outcomes([introduced("0"), fixed("3.0")], ["1.2.3", "2.9.9", "3.0.4", "3.1.0"]) ==
               [:affected, :affected, :undetermined, :unaffected]
    end

    test "an unreadable end matters only from the start of the range" do
      assert outcomes([introduced("2.0.0"), fixed("later")], ["1.9.0", "2.0.0"]) ==
               [:unaffected, :undetermined]
    end

    test "an unreadable start does not matter once the range has ended" do
      assert outcomes([introduced("early"), fixed("2.0.0")], ["1.0.0", "2.0.0"]) ==
               [:undetermined, :unaffected]
    end

    test "another range that holds the version settles it" do
      ranges = [
        %{"type" => "SEMVER", "events" => [introduced("early"), fixed("5.0.0")]},
        %{"type" => "SEMVER", "events" => [introduced("1.0.0"), fixed("2.0.0")]}
      ]

      record = record("A", "pkg", [], %{"affected" => [entry("pkg", %{"ranges" => ranges})]})
      assert outcome(record, "1.5.0") == :affected
      assert outcome(record, "3.0.0") == :undetermined
    end

    test "an event of an unknown kind is not ignored" do
      assert outcomes([introduced("1.0.0"), %{"limit" => "2.0.0"}], ["1.5.0"]) == [:undetermined]
    end

    test "a locked version that cannot be read is undetermined" do
      assert outcomes([introduced("0")], ["", "main"]) == [:undetermined, :undetermined]
    end
  end

  describe "an entry without a SEMVER range" do
    test "is undetermined with GIT, ECOSYSTEM or no ranges and no versions" do
      for ranges <- [[%{"type" => "GIT"}], [%{"type" => "ECOSYSTEM", "events" => []}], []] do
        affected = [entry("pkg", %{"ranges" => ranges})]

        assert outcome(record("A", "pkg", [], %{"affected" => affected}), "1.0.0") ==
                 :undetermined
      end
    end

    test "is settled by its list of versions" do
      affected = [entry("pkg", %{"ranges" => [%{"type" => "GIT"}], "versions" => ["1.0.0"]})]
      record = record("A", "pkg", [], %{"affected" => affected})
      assert outcome(record, "1.0.0") == :affected
      assert outcome(record, "1.0.1") == :unaffected
    end
  end

  describe "records of one advisory" do
    test "are one finding, matched when either matches" do
      eef =
        record("EEF-1", "pkg", [introduced("0.5.9"), fixed("1.0.0")], %{
          "aliases" => ["CVE-1", "GHSA-1"]
        })

      ghsa =
        record("GHSA-1", "pkg", [introduced("0.5.8"), fixed("1.0.0")], %{"aliases" => ["CVE-1"]})

      index = index([eef, ghsa])

      assert [{:affected, both}] = Matcher.match(index, "pkg", "0.6.0")
      assert both.ids == ["CVE-1", "EEF-1", "GHSA-1"]
      assert both.matched_by == ["EEF-1", "GHSA-1"]
      assert both.fixed_in == ["1.0.0"]

      assert [{:affected, %{matched_by: ["GHSA-1"]}}] = Matcher.match(index, "pkg", "0.5.8")
    end

    test "are joined through a record read later" do
      records = [
        record("A", "pkg", [introduced("0")], %{"aliases" => ["X"]}),
        record("B", "pkg", [introduced("0")], %{"aliases" => ["Y"]}),
        record("C", "pkg", [introduced("0")], %{"aliases" => ["X", "Y"]})
      ]

      for order <- [records, Enum.reverse(records)] do
        assert [{:affected, %{matched_by: ["A", "B", "C"]}}] =
                 Matcher.match(index(order), "pkg", "1.0.0")
      end
    end

    test "without a common name stay apart" do
      index =
        index([record("A", "pkg", [introduced("0")]), record("B", "pkg", [introduced("0")])])

      assert [_, _] = Matcher.match(index, "pkg", "1.0.0")
    end

    test "that are withdrawn do not match and do not hide a live one" do
      live = record("EEF-1", "pkg", [introduced("0")], %{"aliases" => ["GHSA-1"]})
      withdrawn = %{"withdrawn" => "2026-01-01T00:00:00Z"}
      gone = record("GHSA-1", "pkg", [introduced("0")], withdrawn)

      assert [{:affected, %{matched_by: ["EEF-1"]}}] =
               Matcher.match(index([live, gone]), "pkg", "1.0.0")

      other = record("B", "other", [introduced("0")])
      assert Matcher.match(index([gone, other]), "pkg", "1.0.0") == []
    end
  end

  describe "severity" do
    defp severity_of(fields) do
      index = index([record("A", "pkg", [introduced("0")], fields)])
      [{:affected, finding}] = Matcher.match(index, "pkg", "1.0.0")
      finding.severity
    end

    test "is scored from CVSS 3 and 4 vectors" do
      assert %{rating: "critical", score: 9.8} = severity_of(severity([@v3_critical]))
      assert %{rating: "high", score: 8.7} = severity_of(severity([@v4_high]))
    end

    test "is the highest of several, all kept" do
      assert %{score: 9.8, vectors: [%{vector: @v4_high}, %{vector: @v3_critical}]} =
               severity_of(severity([@v4_high, @v3_critical]))
    end

    test "is unscored without a vector that can be scored, never a default" do
      assert severity_of(%{}) == %{rating: "unscored", score: nil, vectors: []}

      assert severity_of(severity(["CVSS:9.9/AV:N"])) ==
               %{
                 rating: "unscored",
                 score: nil,
                 vectors: [%{vector: "CVSS:9.9/AV:N", score: nil}]
               }
    end
  end
end
