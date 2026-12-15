defmodule Giulia.Context.Toolchain do
  @moduledoc """
  The Elixir and OTP versions a project declares, compared with the
  daemon's own.

  Some answers depend on the daemon's versions, not the project's: the
  Elixir/OTP export lists and `use` expansions behind `undefined_calls`,
  and the xref compile, which runs with the daemon's Elixir. This module
  reads what the project declares, as text, never executing it:

    * the `elixir:` requirement in `mix.exs` (`"~> 1.15"`);
    * pinned versions in `.tool-versions` (asdf) or `mise.toml` /
      `.mise.toml`: the Elixir version, and the OTP release from the
      `erlang` entry or the `-otp-NN` suffix of the Elixir version.

  A mismatch is reported when the daemon's Elixir does not satisfy the
  requirement, when a pinned Elixir differs in major or minor version, or
  when a pinned OTP release differs. A project that only states a
  requirement the daemon satisfies has no mismatch: what it runs on is not
  known.
  """

  @version_files [".tool-versions", "mise.toml", ".mise.toml"]

  @type report :: %{
          project: %{
            elixir_requirement: String.t() | nil,
            elixir: String.t() | nil,
            otp: String.t() | nil,
            sources: [String.t()]
          },
          daemon: %{elixir: String.t(), otp: String.t()},
          mismatches: [String.t()]
        }

  @doc "The daemon's own Elixir version and OTP release."
  @spec daemon() :: %{elixir: String.t(), otp: String.t()}
  def daemon,
    do: %{elixir: System.version(), otp: List.to_string(:erlang.system_info(:otp_release))}

  @doc "What `project_path` declares, the daemon's versions, and the mismatches."
  @spec report(String.t(), %{elixir: String.t(), otp: String.t()}) :: report()
  def report(project_path, daemon \\ daemon()) do
    requirement = mix_requirement(project_path)
    {pinned, pinned_source} = pinned_versions(project_path)
    elixir = pinned[:elixir] && strip_otp(pinned[:elixir])
    otp = pinned[:otp] || (pinned[:elixir] && otp_suffix(pinned[:elixir]))

    sources =
      Enum.reject([requirement && "mix.exs", pinned_source], &is_nil/1)

    %{
      project: %{elixir_requirement: requirement, elixir: elixir, otp: otp, sources: sources},
      daemon: daemon,
      mismatches:
        Enum.reject(
          [
            requirement_mismatch(requirement, daemon.elixir),
            elixir_mismatch(elixir, daemon.elixir, pinned_source),
            otp_mismatch(otp, daemon.otp, pinned_source)
          ],
          &is_nil/1
        )
    }
  end

  @doc """
  A note for answers that depend on the daemon's versions, or none when the
  project declares nothing the daemon contradicts.
  """
  @spec notes(String.t()) :: [String.t()]
  def notes(project_path) do
    case report(project_path).mismatches do
      [] ->
        []

      mismatches ->
        [
          "Elixir/OTP export lists and use expansions come from the daemon, whose versions " <>
            "differ from the project's: " <> Enum.join(mismatches, "; ")
        ]
    end
  end

  defp mix_requirement(project_path) do
    with {:ok, source} <- File.read(Path.join(project_path, "mix.exs")),
         [_, requirement] <- Regex.run(~r/\belixir:\s*"([^"]+)"/, source) do
      requirement
    else
      _ -> nil
    end
  end

  # The first version file found: its pinned Elixir and Erlang versions.
  defp pinned_versions(project_path) do
    Enum.find_value(@version_files, {%{}, nil}, fn name ->
      case File.read(Path.join(project_path, name)) do
        {:ok, content} ->
          case parse_versions(name, content) do
            versions when map_size(versions) > 0 -> {versions, name}
            _ -> nil
          end

        {:error, _} ->
          nil
      end
    end)
  end

  # .tool-versions: `elixir 1.19.7-otp-28` (several versions: the first wins).
  defp parse_versions(".tool-versions", content) do
    for line <- String.split(content, "\n"),
        [tool, version | _] <- [String.split(String.trim(line))],
        tool in ["elixir", "erlang"],
        into: %{},
        do: {tool_key(tool), version}
  end

  # mise.toml: `elixir = "1.19.7-otp-28"` or `erlang = ["28.1"]`.
  defp parse_versions(_mise, content) do
    for [_, tool, version] <-
          Regex.scan(~r/^\s*(elixir|erlang)\s*=\s*\[?\s*"([^"]+)"/m, content),
        into: %{},
        do: {tool_key(tool), version}
  end

  defp tool_key("elixir"), do: :elixir
  defp tool_key("erlang"), do: :otp

  defp strip_otp(version), do: version |> String.split("-otp-") |> hd()

  defp otp_suffix(version) do
    case String.split(version, "-otp-") do
      [_, otp] -> otp
      _ -> nil
    end
  end

  defp requirement_mismatch(nil, _daemon), do: nil

  defp requirement_mismatch(requirement, daemon_elixir) do
    with {:ok, parsed} <- Version.parse_requirement(requirement),
         {:ok, daemon} <- Version.parse(daemon_elixir),
         false <- Version.match?(daemon, parsed) do
      "the daemon's Elixir #{daemon_elixir} does not satisfy the project's requirement " <>
        "#{requirement} (mix.exs)"
    else
      _ -> nil
    end
  end

  defp elixir_mismatch(nil, _daemon, _source), do: nil

  defp elixir_mismatch(pinned, daemon_elixir, source) do
    with {:ok, pinned_minor} <- major_minor(pinned),
         {:ok, daemon_minor} <- major_minor(daemon_elixir),
         true <- pinned_minor != daemon_minor do
      "the project pins Elixir #{pinned} (#{source}), the daemon runs #{daemon_elixir}"
    else
      _ -> nil
    end
  end

  defp otp_mismatch(nil, _daemon, _source), do: nil

  defp otp_mismatch(pinned, daemon_otp, source) do
    if otp_major(pinned) != otp_major(daemon_otp),
      do: "the project pins OTP #{pinned} (#{source}), the daemon runs OTP #{daemon_otp}",
      else: nil
  end

  defp major_minor(version) do
    case Regex.run(~r/^(\d+)\.(\d+)/, version) do
      [_, major, minor] -> {:ok, {major, minor}}
      _ -> :error
    end
  end

  defp otp_major(version), do: version |> String.split(".") |> hd()
end
