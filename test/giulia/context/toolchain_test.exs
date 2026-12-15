defmodule Giulia.Context.ToolchainTest do
  @moduledoc """
  The Elixir and OTP versions a project declares (mix.exs requirement,
  .tool-versions, mise.toml) are compared with the daemon's, and every
  mismatch is reported: an unmet requirement, a different pinned Elixir
  minor version, a different pinned OTP release.
  """
  use ExUnit.Case, async: true

  alias Giulia.Context.Toolchain

  @daemon %{elixir: "1.19.7", otp: "28"}

  setup do
    project =
      Path.join(System.tmp_dir!(), "giulia_toolchain_#{System.unique_integer([:positive])}")

    File.mkdir_p!(project)
    on_exit(fn -> File.rm_rf!(project) end)
    %{project: project}
  end

  defp mix_exs(project, requirement),
    do:
      File.write!(Path.join(project, "mix.exs"), """
      defmodule P.MixProject do
        use Mix.Project
        def project, do: [app: :p, version: "0.1.0", elixir: "#{requirement}"]
      end
      """)

  defp file(project, name, content), do: File.write!(Path.join(project, name), content)

  test "a requirement the daemon satisfies, nothing pinned: no mismatch", %{project: project} do
    mix_exs(project, "~> 1.15")

    assert %{
             project: %{
               elixir_requirement: "~> 1.15",
               elixir: nil,
               otp: nil,
               sources: ["mix.exs"]
             },
             daemon: @daemon,
             mismatches: []
           } = Toolchain.report(project, @daemon)
  end

  # Protects the requirement check: a project needing a newer Elixir.
  test "a requirement the daemon does not satisfy is a mismatch", %{project: project} do
    mix_exs(project, "~> 1.20")

    assert [mismatch] = Toolchain.report(project, @daemon).mismatches
    assert mismatch =~ "does not satisfy the project's requirement ~> 1.20"
  end

  # Protects the pinned checks: Elixir minor version and OTP release, the
  # OTP release read from the -otp-NN suffix.
  test "a pinned Elixir and OTP the daemon does not run are mismatches", %{project: project} do
    file(project, ".tool-versions", "elixir 1.17.3-otp-26\n")

    report = Toolchain.report(project, @daemon)

    assert %{elixir: "1.17.3", otp: "26", sources: [".tool-versions"]} = report.project
    assert [elixir, otp] = report.mismatches
    assert elixir =~ "pins Elixir 1.17.3"
    assert otp =~ "pins OTP 26"
  end

  test "an erlang entry gives the OTP release; same versions match", %{project: project} do
    file(project, ".tool-versions", "erlang 28.5.0.10\nelixir 1.19.5-otp-28\n")

    assert %{project: %{elixir: "1.19.5", otp: "28.5.0.10"}, mismatches: []} =
             Toolchain.report(project, @daemon)
  end

  test "an older OTP pinned through erlang is a mismatch", %{project: project} do
    file(project, ".tool-versions", "erlang 27.3.4.19\nelixir 1.19.5-otp-27\n")

    assert [otp] = Toolchain.report(project, @daemon).mismatches
    assert otp =~ "pins OTP 27.3.4.19"
  end

  test "mise.toml is read, list form included", %{project: project} do
    file(project, "mise.toml", "[tools]\nelixir = [\"1.18.4-otp-27\"]\nerlang = \"27.2\"\n")

    assert %{project: %{elixir: "1.18.4", otp: "27.2", sources: ["mise.toml"]}} =
             Toolchain.report(project, @daemon)
  end

  test ".tool-versions wins over mise.toml", %{project: project} do
    file(project, ".tool-versions", "elixir 1.19.7-otp-28\n")
    file(project, "mise.toml", "[tools]\nelixir = \"1.15.0\"\n")

    assert %{project: %{elixir: "1.19.7", sources: [".tool-versions"]}, mismatches: []} =
             Toolchain.report(project, @daemon)
  end

  test "nothing declared, or unreadable values: nothing reported", %{project: project} do
    assert %{
             project: %{elixir_requirement: nil, elixir: nil, otp: nil, sources: []},
             mismatches: []
           } =
             Toolchain.report(project, @daemon)

    mix_exs(project, "not a requirement")
    file(project, ".tool-versions", "elixir ref:main\nnodejs 20\n")

    assert %{mismatches: []} = Toolchain.report(project, @daemon)
  end

  test "notes name the mismatches, or are empty", %{project: project} do
    assert Toolchain.notes(project) == []

    mix_exs(project, "~> 99.0")
    assert [note] = Toolchain.notes(project)
    assert note =~ "come from the daemon" and note =~ "~> 99.0"
  end

  test "the index status carries the report", %{project: project} do
    mix_exs(project, "~> 1.15")
    status = Giulia.Context.Indexer.status_with_cache(project)
    assert %{project: %{elixir_requirement: "~> 1.15"}} = status.toolchain
  end
end
