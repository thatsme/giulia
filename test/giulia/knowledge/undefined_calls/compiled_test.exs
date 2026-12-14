defmodule Giulia.Knowledge.UndefinedCalls.CompiledTest do
  @moduledoc """
  The compiled route reports exactly the undefined remote calls into
  project modules, never calls into Elixir/OTP; it drops stale modules to
  the source route; and a compiled file's verdicts come from the compiler,
  not from source-route gaps.
  """
  # Compiler options are global: fixtures are compiled with debug_info on.
  use ExUnit.Case, async: false

  alias Giulia.Knowledge.UndefinedCalls
  alias Giulia.Knowledge.UndefinedCalls.Compiled

  @moduletag :tmp_dir

  # Writes `source` to <dir>/lib/<name>, compiles it into <dir>/ebin.
  defp compile!(dir, name, source) do
    path = Path.join([dir, "lib", name])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, source)
    ebin = Path.join(dir, "ebin")
    File.mkdir_p!(ebin)

    write_beams!(source, path, ebin, true)
    {path, ebin}
  end

  defp write_beams!(source, path, ebin, debug_info?) do
    previous = Code.get_compiler_option(:debug_info)
    Code.put_compiler_option(:debug_info, debug_info?)

    try do
      for {module, binary} <- Code.compile_string(source, path) do
        File.write!(Path.join(ebin, "#{module}.beam"), binary)
      end
    after
      Code.put_compiler_option(:debug_info, previous)
    end
  end

  defp project(prefix) do
    """
    defmodule #{prefix}.A do
      def ok, do: #{prefix}.B.f(1)
      def bad_arity, do: #{prefix}.B.f(1, 2)
      def missing, do: #{prefix}.B.gone()
      def private, do: #{prefix}.B.hidden(1)
      def std, do: Enum.map([1], & &1)
    end

    defmodule #{prefix}.B do
      def f(x), do: hidden(x)
      defp hidden(x), do: x
    end
    """
  end

  defp prefix, do: "CompiledFixture#{System.unique_integer([:positive])}"

  test "reports undefined, wrong-arity and private calls into project modules only", %{
    tmp_dir: dir
  } do
    p = prefix()
    {path, ebin} = compile!(dir, "a.ex", project(p))

    assert {:ok, result} = Compiled.check(ebin)
    assert MapSet.member?(result.sources, path)

    assert [
             %{line: 3, call: "#{p}.B.f/2", reason: "f defined with arity 1, called with 2"},
             %{line: 4, call: "#{p}.B.gone/0", reason: "no function named gone"},
             %{line: 5, call: "#{p}.B.hidden/1", reason: "#{p}.B.hidden/1 is private"}
           ] == Enum.map(result.findings, &Map.take(&1, [:line, :call, :reason]))
  end

  test "a module whose source is newer than its .beam is stale and left out", %{tmp_dir: dir} do
    {path, ebin} = compile!(dir, "a.ex", project(prefix()))
    File.touch!(path, System.os_time(:second) + 60)

    assert {:ok, %{sources: sources, findings: []}} = Compiled.check(ebin)
    refute MapSet.member?(sources, path)
  end

  # Protects: a file touched but not changed (checkout, copy) stays on the
  # compiled route once a compile has run after the touch. Mix compares
  # content and leaves its .beam older than the source, so the mtime rule
  # alone sent it to the source route until its content changed.
  test "a source touched before the last compile started is fresh", %{tmp_dir: dir} do
    p = prefix()
    {path, ebin} = compile!(dir, "a.ex", project(p))
    touched = System.os_time(:second) + 60
    File.touch!(path, touched)

    assert {:ok, %{sources: sources, findings: findings}} = Compiled.check(ebin, touched + 1)
    assert MapSet.member?(sources, path)
    assert length(findings) == 3
  end

  # Protects: a file modified after the compile started may hold changes
  # the compile never saw; it stays stale, also within the same second.
  test "a source modified at or after the compile start is stale", %{tmp_dir: dir} do
    {path, ebin} = compile!(dir, "a.ex", project(prefix()))
    modified = System.os_time(:second) + 60
    File.touch!(path, modified)

    for compiled_since <- [modified, modified - 1] do
      assert {:ok, %{sources: sources}} = Compiled.check(ebin, compiled_since)
      refute MapSet.member?(sources, path)
    end
  end

  test "without a compile start the modification-time rule is unchanged", %{tmp_dir: dir} do
    {path, ebin} = compile!(dir, "a.ex", project(prefix()))

    assert {:ok, %{sources: fresh}} = Compiled.check(ebin, nil)
    assert MapSet.member?(fresh, path)

    File.touch!(path, System.os_time(:second) + 60)
    assert {:ok, %{sources: stale}} = Compiled.check(ebin, nil)
    refute MapSet.member?(stale, path)
  end

  test "a module whose source no longer exists is stale", %{tmp_dir: dir} do
    {path, ebin} = compile!(dir, "a.ex", project(prefix()))
    File.rm!(path)

    assert {:ok, %{sources: sources, findings: []}} = Compiled.check(ebin)
    assert MapSet.size(sources) == 0
  end

  test ".beam files without debug information are an error, not an empty result",
       %{tmp_dir: dir} do
    path = Path.join(dir, "a.ex")
    source = project(prefix())
    File.write!(path, source)
    ebin = Path.join(dir, "ebin")
    File.mkdir_p!(ebin)
    write_beams!(source, path, ebin, false)

    assert {:error, "no .beam in " <> rest} = Compiled.check(ebin)
    assert rest =~ "debug_info: false"
  end

  test "a directory without .beam files is an error", %{tmp_dir: dir} do
    assert {:error, "no .beam files in " <> _} = Compiled.check(dir)
  end

  describe "routes in check_sources" do
    test "a compiled file takes its verdicts from the compiler", %{tmp_dir: dir} do
      p = prefix()

      source = """
      defmodule #{p}.Router do
        use GenServer
        def r, do: #{p}.Router.gone()
      end
      """

      {path, ebin} = compile!(dir, "router.ex", source)
      {:ok, compiled} = Compiled.check(ebin)

      test_file = "defmodule #{p}.T do\n  def t, do: #{p}.Router.missing()\nend\n"

      report =
        UndefinedCalls.check_sources(
          [{path, source}, {Path.join(dir, "test/t.ex"), test_file}],
          compiled: {:ok, compiled}
        )

      assert report.routes.compiled == [path]
      assert report.routes.source == [Path.join(dir, "test/t.ex")]

      assert [
               %{call: "#{p}.Router.gone/0", route: "compiled", line: 3},
               %{call: "#{p}.Router.missing/0", route: "source", line: 2}
             ] == Enum.map(report.findings, &Map.take(&1, [:call, :route, :line]))
    end

    test "a compiled-route error sends every file to source and says so", %{tmp_dir: dir} do
      report =
        UndefinedCalls.check_sources([{Path.join(dir, "m.ex"), "defmodule M do\nend\n"}],
          compiled: {:error, "no .beam files in x"}
        )

      assert report.routes.compiled == []
      assert Enum.any?(report.notes, &(&1 =~ "Compiled route unavailable (no .beam files in x)"))
    end
  end
end
