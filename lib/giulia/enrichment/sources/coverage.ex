defmodule Giulia.Enrichment.Sources.Coverage do
  @moduledoc """
  Test coverage per function, from an ExCoveralls JSON report
  (`mix coveralls.json`, written to `cover/excoveralls.json`).

  Format (ExCoveralls 0.18):

      {"source_files": [
        {"name": "lib/app/x.ex", "source": "...", "coverage": [null, 1, 0, ...]}
      ]}

  `coverage` has one entry per line of the file, from line 1: `null` for a
  line with no executable code, otherwise how many times the tests ran it.

  For each indexed function of a reported file, the lines of its range
  (`Giulia.Enrichment.FunctionIndex`: from its first line to the line
  before the next function) are counted: *relevant* lines are the
  executable ones, *covered* the ones run at least once. A function with
  relevant lines gives a finding unless every one of them is covered:

    * `uncovered` — no line run by any test;
    * `partially_covered` — some lines run, some not.

  Each finding carries `covered_lines` and `relevant_lines`. Severities are
  in the `coverage` source of `priv/config/enrichment_sources.json`. A
  fully covered function and a function without executable lines (a
  `defdelegate`, a macro whose body is only quoted) give none; files the
  report leaves out give none either, since the report says nothing about
  them.
  """

  @behaviour Giulia.Enrichment.Source

  alias Giulia.Enrichment.{FunctionIndex, Registry}

  @impl true
  def tool_name, do: :coverage

  @impl true
  def target_granularity, do: :function

  @impl true
  def parse(payload_path, project_path)
      when is_binary(payload_path) and is_binary(project_path) do
    with {:ok, content} <- read(payload_path),
         {:ok, %{"source_files" => files}} when is_list(files) <- decode(content) do
      index = FunctionIndex.build(project_path)

      findings =
        for %{"name" => name, "coverage" => lines} when is_binary(name) and is_list(lines) <-
              files,
            entry <- FunctionIndex.functions_in(index, name),
            finding <- List.wrap(function_finding(entry, lines)),
            do: Map.put(finding, :file, name)

      {:ok, findings}
    else
      {:ok, _other} -> {:error, {:invalid_format, "no \"source_files\" list"}}
      {:error, _} = error -> error
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, content} -> {:ok, content}
      {:error, reason} -> {:error, {:read_failed, reason}}
    end
  end

  defp decode(content) do
    case Jason.decode(content) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, error} -> {:error, {:invalid_json, Exception.message(error)}}
    end
  end

  defp function_finding(entry, lines) do
    last = if entry.line_end == :infinity, do: length(lines), else: entry.line_end
    hits = lines |> Enum.slice((entry.line_start - 1)..(last - 1)//1) |> Enum.filter(&is_integer/1)
    relevant = length(hits)
    covered = Enum.count(hits, &(&1 > 0))

    cond do
      relevant == 0 or covered == relevant ->
        nil

      covered == 0 ->
        message = "not run by any test (0 of #{relevant} executable lines)"
        finding(entry, "uncovered", message, covered, relevant)

      true ->
        message =
          "#{covered} of #{relevant} executable lines run by tests " <>
            "(#{div(covered * 100, relevant)}%)"

        finding(entry, "partially_covered", message, covered, relevant)
    end
  end

  defp finding(entry, check, message, covered, relevant) do
    %{
      scope: :function,
      module: entry.module,
      function: entry.function,
      arity: entry.arity,
      severity: Registry.severity_for(:coverage, check),
      check: check,
      message: message,
      line: entry.line_start,
      covered_lines: covered,
      relevant_lines: relevant
    }
  end
end
