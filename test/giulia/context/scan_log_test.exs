defmodule Giulia.Context.ScanLogTest do
  @moduledoc """
  The scan log keeps, per project, the scans that ended (with kind,
  outcome, files and duration), newest first and bounded; a scan that was
  never started leaves no entry.
  """
  use ExUnit.Case, async: true

  alias Giulia.Context.ScanLog

  test "a started then finished scan is one entry with its duration" do
    log =
      ScanLog.new()
      |> ScanLog.start("/p", "scan")
      |> ScanLog.finish("/p", "ok", 12)

    assert [%{kind: "scan", outcome: "ok", files: 12, error: nil} = entry] =
             ScanLog.entries(log, "/p")

    assert is_integer(entry.duration_ms) and entry.duration_ms >= 0
    assert %DateTime{} = entry.started_at
  end

  test "a finish without a running scan changes nothing" do
    assert ScanLog.finish(ScanLog.new(), "/p", "ok", 1) == ScanLog.new()
  end

  test "a project with no scans has no entries; projects are kept apart" do
    log = ScanLog.new() |> ScanLog.start("/a", "refresh") |> ScanLog.finish("/a", "unchanged", 0)

    assert ScanLog.entries(log, "/b") == []
    assert [%{kind: "refresh", outcome: "unchanged", files: 0}] = ScanLog.entries(log, "/a")
  end

  test "a failure keeps its reason" do
    log =
      ScanLog.new()
      |> ScanLog.start("/p", "forced scan")
      |> ScanLog.finish("/p", "failed", 0, "boom")

    assert [%{outcome: "failed", error: "boom"}] = ScanLog.entries(log, "/p")
  end

  test "a restart of a running scan keeps the newer start only" do
    log =
      ScanLog.new()
      |> ScanLog.start("/p", "refresh")
      |> ScanLog.start("/p", "forced scan")
      |> ScanLog.finish("/p", "ok", 3)

    assert [%{kind: "forced scan"}] = ScanLog.entries(log, "/p")
  end

  test "a warm restore is an entry without a duration" do
    log = ScanLog.restored(ScanLog.new(), "/p", 40)

    assert [%{kind: "warm restore", duration_ms: nil, files: 40, outcome: "ok"}] =
             ScanLog.entries(log, "/p")
  end

  test "newest first, at most 20 per project" do
    log =
      Enum.reduce(1..25, ScanLog.new(), fn n, log ->
        log |> ScanLog.start("/p", "scan") |> ScanLog.finish("/p", "ok", n)
      end)

    entries = ScanLog.entries(log, "/p")
    assert length(entries) == 20
    assert hd(entries).files == 25
    assert List.last(entries).files == 6
  end
end
