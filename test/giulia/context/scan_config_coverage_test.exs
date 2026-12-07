defmodule Giulia.Context.ScanConfigCoverageTest do
  @moduledoc """
  The daemon compiles target projects with MIX_ENV=test only. Any path
  the :dev elixirc_paths clause compiles that :test leaves out has no
  BEAMs, and must be reported rather than silently missing.
  """
  use ExUnit.Case, async: true

  alias Giulia.Context.ScanConfig

  @moduletag :tmp_dir

  defp coverage(dir, mix_exs) do
    File.write!(Path.join(dir, "mix.exs"), mix_exs)
    ScanConfig.compile_coverage(dir)
  end

  test "the standard test/support idiom is complete", %{tmp_dir: dir} do
    assert %{env: "test", complete: true, missing_paths: [], reason: nil} =
             coverage(dir, """
             defmodule P.MixProject do
               defp elixirc_paths(:test), do: ["lib", "test/support"]
               defp elixirc_paths(_), do: ["lib"]
             end
             """)
  end

  test "a path only :dev compiles is reported missing", %{tmp_dir: dir} do
    assert %{complete: false, missing_paths: ["dev/tools"]} =
             coverage(dir, """
             defmodule P.MixProject do
               defp elixirc_paths(:dev), do: ["lib", "dev/tools"]
               defp elixirc_paths(_), do: ["lib/"]
             end
             """)
  end

  test "a dev path under a test root is covered", %{tmp_dir: dir} do
    assert %{complete: true} =
             coverage(dir, """
             defmodule P.MixProject do
               defp elixirc_paths(:dev), do: ["lib/web"]
               defp elixirc_paths(_), do: ["lib"]
             end
             """)
  end

  test "an `env in [...]` guard is evaluated", %{tmp_dir: dir} do
    assert %{complete: true} =
             coverage(dir, """
             defmodule P.MixProject do
               defp elixirc_paths(env) when env in [:dev, :test], do: ["lib", "support"]
               defp elixirc_paths(_), do: ["lib"]
             end
             """)
  end

  test "an unevaluable guard makes coverage incomplete with a reason", %{tmp_dir: dir} do
    assert %{complete: false, missing_paths: [], reason: reason} =
             coverage(dir, """
             defmodule P.MixProject do
               defp elixirc_paths(env) when is_atom(env), do: ["lib"]
             end
             """)

    assert reason =~ "not statically resolvable"
  end

  test "no clause matching an env is incomplete", %{tmp_dir: dir} do
    assert %{complete: false} =
             coverage(dir, """
             defmodule P.MixProject do
               defp elixirc_paths(:prod), do: ["lib"]
             end
             """)
  end

  test "without elixirc_paths clauses both envs compile the same paths", %{tmp_dir: dir} do
    assert %{complete: true} = coverage(dir, "defmodule P.MixProject do\nend\n")
  end

  test "a missing mix.exs is incomplete: nothing is compiled", %{tmp_dir: dir} do
    assert %{complete: false, reason: "no mix.exs: nothing is compiled"} =
             ScanConfig.compile_coverage(dir)
  end
end
