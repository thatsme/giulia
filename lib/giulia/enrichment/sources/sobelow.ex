defmodule Giulia.Enrichment.Sources.Sobelow do
  @moduledoc """
  Parses `mix sobelow --format json` output (security findings for
  Phoenix and Plug applications) into normalized
  `Giulia.Enrichment.Source.finding/0` entries.

  Format (Sobelow 0.13+):

      {
        "findings": {
          "high_confidence":   [{"type": "...", "file": "...", "line": 54, "variable": "..."}],
          "medium_confidence": [...],
          "low_confidence":    [...]
        },
        "total_findings": 1,
        "sobelow_version": "0.19.0"
      }

  `type` is `"<Check>: <description>"` (`"Misc.BinToTerm: Unsafe
  `binary_to_term`"`); the check becomes the finding's `check`. Findings
  about a router pipeline or the configuration carry `pipeline` instead of
  `variable`. The severity comes from the confidence group, through the
  `severity_map` of the `sobelow` source in
  `priv/config/enrichment_sources.json`.

  The location is resolved with `Giulia.Enrichment.FunctionIndex`: the
  function whose lines cover it, otherwise the file's module (a finding in
  a configuration file, or with no line, attaches to a module named after
  the file).
  """

  @behaviour Giulia.Enrichment.Source

  alias Giulia.Enrichment.{FunctionIndex, Registry}

  @groups ~w(high_confidence medium_confidence low_confidence)

  @impl true
  def tool_name, do: :sobelow

  @impl true
  def target_granularity, do: :line

  @impl true
  def parse(payload_path, project_path)
      when is_binary(payload_path) and is_binary(project_path) do
    with {:ok, content} <- read(payload_path),
         {:ok, %{"findings" => groups}} when is_map(groups) <- decode(content) do
      index = FunctionIndex.build(project_path)

      findings =
        for group <- @groups,
            finding <- List.wrap(groups[group]),
            is_map(finding),
            do: to_finding(finding, group, index)

      {:ok, findings}
    else
      {:ok, _other} -> {:error, {:invalid_format, "no \"findings\" object"}}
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

  defp to_finding(finding, group, index) do
    type = to_string(finding["type"] || "Unknown")
    line = positive_integer(finding["line"])

    base =
      %{
        severity: Registry.severity_for(:sobelow, group),
        check: type |> String.split(":", parts: 2) |> hd() |> String.trim(),
        message: message(type, finding)
      }
      |> put_line(line)
      |> put_file(finding["file"])

    case FunctionIndex.resolve(index, finding["file"], line) do
      {:function, entry} ->
        Map.merge(base, %{
          scope: :function,
          module: entry.module,
          function: entry.function,
          arity: entry.arity
        })

      {:module, module} ->
        Map.merge(base, %{scope: :module, module: module})

      {:module_ambiguous, module} ->
        Map.merge(base, %{scope: :module, module: module, resolution_ambiguous: true})
    end
  end

  defp message(type, %{"variable" => variable}) when is_binary(variable) and variable != "",
    do: "#{type} (variable `#{variable}`)"

  defp message(type, %{"pipeline" => pipeline}) when is_binary(pipeline) and pipeline != "",
    do: "#{type} (pipeline `#{pipeline}`)"

  defp message(type, _finding), do: type

  defp positive_integer(n) when is_integer(n) and n > 0, do: n
  defp positive_integer(_), do: nil

  defp put_line(map, nil), do: map
  defp put_line(map, line), do: Map.put(map, :line, line)

  defp put_file(map, file) when is_binary(file), do: Map.put(map, :file, file)
  defp put_file(map, _file), do: map
end
