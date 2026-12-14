defmodule Giulia.Intelligence.ReportRules do
  @moduledoc """
  The report-generation rules (`docs/REPORT_RULES.md`) served by
  `GET /api/discovery/report_rules`, `GET /api/intelligence/report_rules`
  and their MCP tools.

  The daemon's own copy is embedded at compile time, so it is available
  whatever is mounted under `/projects`; editing the file triggers a
  recompile. An analysed project's own `docs/REPORT_RULES.md`, when it has
  one, takes precedence.
  """

  @external_resource Path.expand("../../../docs/REPORT_RULES.md", __DIR__)
  @bundled File.read!(Path.expand("../../../docs/REPORT_RULES.md", __DIR__))

  @doc "The daemon's own copy of the rules."
  @spec bundled() :: String.t()
  def bundled, do: @bundled

  @doc """
  The rules for `project_path`: its `docs/REPORT_RULES.md` when readable,
  else the daemon's own copy.
  """
  @spec content(String.t() | nil) :: String.t()
  def content(project_path) when is_binary(project_path) and project_path != "" do
    case File.read(local_path(project_path)) do
      {:ok, text} -> text
      {:error, _} -> @bundled
    end
  end

  def content(_project_path), do: @bundled

  @doc "Where a project's own copy would be; `nil` without a project."
  @spec local_path(String.t() | nil) :: String.t() | nil
  def local_path(project_path) when is_binary(project_path) and project_path != "",
    do: Path.join([project_path, "docs", "REPORT_RULES.md"])

  def local_path(_project_path), do: nil

  @doc """
  The host path of the rules as a client would read them:
  `$GIULIA_HOST_HOME/.claude/REPORT_RULES.md`, else the same under `~`.
  """
  @spec host_path() :: String.t()
  def host_path do
    case System.get_env("GIULIA_HOST_HOME") do
      home when is_binary(home) and home != "" -> Path.join([home, ".claude", "REPORT_RULES.md"])
      _ -> "~/.claude/REPORT_RULES.md"
    end
  end
end
