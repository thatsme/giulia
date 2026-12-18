defmodule Giulia.Enrichment.Sources.CoverageTest do
  @moduledoc """
  ExCoveralls JSON into per-function coverage findings: executable lines
  of each function's range, uncovered and partially covered functions,
  nothing for fully covered ones or files the report leaves out.
  """
  use ExUnit.Case, async: false

  alias Giulia.Context.Store
  alias Giulia.Enrichment.Registry
  alias Giulia.Enrichment.Sources.Coverage

  setup do
    project = Path.join(System.tmp_dir!(), "giulia_coverage_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(project, "lib"))
    Registry.reload()

    on_exit(fn ->
      Store.clear_asts(project)
      File.rm_rf!(project)
    end)

    # Lines: covered/2 at 2..4, partial/1 at 5..8, untested/0 at 9..11,
    # delegate/1 at 12 (no executable line), last/0 from 13 to the end.
    path = Path.join(project, "lib/calc.ex")
    File.write!(path, "# source\n")

    functions =
      for {name, arity, line} <- [
            {:covered, 2, 2},
            {:partial, 1, 5},
            {:untested, 0, 9},
            {:delegate, 1, 12},
            {:last, 0, 13}
          ],
          do: %{module: "Calc", name: name, arity: arity, line: line, type: :def}

    Store.put_ast(project, path, %{modules: [%{name: "Calc", line: 1}], functions: functions})

    %{project: project}
  end

  defp report!(project, files) do
    path = Path.join(project, "excoveralls.json")
    File.write!(path, Jason.encode!(%{"source_files" => files}))
    path
  end

  @calc_lines [nil, 1, 3, nil, 2, 0, 0, 1, 0, 0, nil, nil, nil, 4, 4]

  # Protects: each function's own executable lines decide, and only
  # functions that are not fully covered are reported.
  test "uncovered and partially covered functions", %{project: project} do
    payload = report!(project, [%{"name" => "lib/calc.ex", "source" => "", "coverage" => @calc_lines}])

    assert {:ok, findings} = Coverage.parse(payload, project)
    by_function = Map.new(findings, &{&1.function, &1})

    assert Map.keys(by_function) |> Enum.sort() == ["partial", "untested"]

    assert %{
             check: "partially_covered",
             severity: :info,
             module: "Calc",
             arity: 1,
             line: 5,
             covered_lines: 2,
             relevant_lines: 4,
             message: "2 of 4 executable lines run by tests (50%)"
           } = by_function["partial"]

    assert %{
             check: "uncovered",
             severity: :warning,
             covered_lines: 0,
             relevant_lines: 2,
             scope: :function
           } = by_function["untested"]
  end

  test "files the report leaves out, unknown files and empty reports give nothing",
       %{project: project} do
    assert {:ok, []} = Coverage.parse(report!(project, []), project)

    payload =
      report!(project, [
        %{"name" => "lib/other.ex", "coverage" => [0, 0]},
        %{"name" => "lib/calc.ex"},
        %{"coverage" => [0]},
        "text"
      ])

    assert {:ok, []} = Coverage.parse(payload, project)
  end

  # Protects: a report from an older, shorter version of a file does not
  # crash or invent lines past its end.
  test "a coverage list shorter than the indexed functions", %{project: project} do
    payload = report!(project, [%{"name" => "lib/calc.ex", "coverage" => [nil, 0, 0]}])

    assert {:ok, [finding]} = Coverage.parse(payload, project)
    assert %{function: "covered", check: "uncovered", relevant_lines: 2} = finding
  end

  test "unreadable, non-JSON and wrongly shaped reports are errors", %{project: project} do
    assert {:error, {:read_failed, :enoent}} =
             Coverage.parse(Path.join(project, "missing.json"), project)

    text = Path.join(project, "cover.txt")
    File.write!(text, "COV    FILE    LINES")
    assert {:error, {:invalid_json, _}} = Coverage.parse(text, project)

    other = Path.join(project, "lcov.json")
    File.write!(other, ~s({"files": {}}))
    assert {:error, {:invalid_format, _}} = Coverage.parse(other, project)
  end

  test "the coverage source is registered with its severities" do
    assert {:ok, Coverage} = Registry.fetch_source("coverage")
    assert Registry.severity_for(:coverage, "uncovered") == :warning
    assert Registry.severity_for(:coverage, "partially_covered") == :info
  end
end
