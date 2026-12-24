defmodule Giulia.Compiled.Records do
  @moduledoc """
  The compiler's view of a project, stored beside its build.

  `mix_compile/3` runs the project's `mix compile` with a tracer
  (`priv/call_tracer.ex`) and stores, per source file, the content hash, what
  the tracer saw and what the compiled modules hold
  (`Giulia.Compiled.BeamReader`). No analysis reads the records: they are
  compared with the graph by `Giulia.Compiled.Comparison`. See
  `docs/plans/compiled-call-records.md`.

  The compile's outcome is what it would be without the records:

    * a compile that fails with the tracer is repeated without it, and that
      second outcome is returned;
    * a failure to store records is logged and leaves the outcome alone.

  Mix recompiles only what changed, and an up-to-date build traces nothing. A
  source file with no record for its present content (a build older than the
  records) therefore forces one full compile. A failed compile leaves the
  stored records as they were.
  """

  alias Giulia.Compiled.BeamReader

  require Logger

  @version 1
  @folder "call_records"

  @type file_record :: %{
          sha: String.t(),
          events: [tuple()],
          modules: [BeamReader.module_info()]
        }
  @type t :: %{
          version: pos_integer(),
          compiled_at: DateTime.t(),
          ebin_dirs: [String.t()],
          files: %{String.t() => file_record()},
          unreadable: [%{module: String.t(), reason: term()}]
        }

  @doc """
  Run `mix compile` for the project with `env` and return its output and exit
  code. `build_path` is the `MIX_BUILD_PATH` of `env`.
  """
  @spec mix_compile(String.t(), String.t(), [{String.t(), String.t()}]) ::
          {String.t(), non_neg_integer()}
  def mix_compile(project_path, build_path, env) do
    previous = previous_files(build_path)

    case traced_compile(project_path, build_path, env, []) do
      {_output, 0} = outcome ->
        traces = take_traces(build_path)

        keep_outcome(outcome, project_path, fn ->
          store_or_force(project_path, build_path, env, previous, traces, outcome)
        end)

      {output, exit_code} ->
        log_failure("traced compile", project_path, output, exit_code)
        plain_compile(project_path, env)
    end
  end

  @doc "The stored records of the build at `build_path`."
  @spec load(String.t()) :: {:ok, t()} | {:error, :none | :other_version}
  def load(build_path) do
    case File.read(records_file(build_path)) do
      {:ok, binary} ->
        case :erlang.binary_to_term(binary) do
          %{version: @version} = records -> {:ok, records}
          _other -> {:error, :other_version}
        end

      {:error, _reason} ->
        {:error, :none}
    end
  end

  # The records are not part of any answer yet: whatever goes wrong with them
  # is reported and must not turn a good compile into a failed one.
  defp keep_outcome(outcome, project_path, fun) do
    fun.()
  rescue
    error ->
      Logger.error(
        "[Records] not stored for #{project_path}: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      outcome
  end

  defp previous_files(build_path) do
    case load(build_path) do
      {:ok, records} -> records.files
      {:error, _reason} -> %{}
    end
  end

  defp store_or_force(project_path, build_path, env, previous, traces, outcome) do
    beams = project_beams(project_path, build_path)
    hashes = Map.new(beams, fn {_beam, source} -> {source, sha(source)} end)

    if Enum.all?(hashes, fn {source, sha} -> recorded?(source, sha, previous, traces) end) do
      store(build_path, beams, hashes, previous, traces)
      outcome
    else
      force(project_path, build_path, env, outcome)
    end
  end

  defp recorded?(source, sha, previous, traces),
    do: is_map_key(traces, source) or match?(%{^source => %{sha: ^sha}}, previous)

  # What a forced compile does not trace has nothing to trace: it is stored
  # with no events, and does not force again.
  defp force(project_path, build_path, env, outcome) do
    case traced_compile(project_path, build_path, env, ["--force"]) do
      {_output, 0} ->
        beams = project_beams(project_path, build_path)
        hashes = Map.new(beams, fn {_beam, source} -> {source, sha(source)} end)
        store(build_path, beams, hashes, %{}, take_traces(build_path))
        outcome

      {output, exit_code} ->
        log_failure("forced compile", project_path, output, exit_code)
        plain_compile(project_path, env)
    end
  end

  defp log_failure(what, project_path, output, exit_code) do
    Logger.warning(
      "[Records] #{what} of #{project_path} failed (exit #{exit_code}), compiling without " <>
        "the tracer: #{String.slice(output, -500, 500)}"
    )
  end

  defp traced_compile(project_path, build_path, env, args) do
    traces = trace_dir(build_path)
    File.rm_rf!(traces)
    File.mkdir_p!(traces)
    tracer = Path.join(to_string(:code.priv_dir(:giulia)), "call_tracer.ex")

    System.cmd(
      "elixir",
      ["-r", tracer, "-S", "mix", "compile", "--tracer", "GiuliaCallTracer"] ++ args,
      cd: project_path,
      stderr_to_stdout: true,
      env: [{"GIULIA_TRACE_DIR", traces} | env]
    )
  end

  defp plain_compile(project_path, env),
    do: System.cmd("mix", ["compile"], cd: project_path, stderr_to_stdout: true, env: env)

  # A file can be traced by several processes; their events are joined.
  defp take_traces(build_path) do
    dir = trace_dir(build_path)

    traces =
      dir
      |> Path.join("*.trace")
      |> Path.wildcard()
      |> Enum.map(&:erlang.binary_to_term(File.read!(&1)))
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Map.new(fn {file, events} -> {file, events |> Enum.concat() |> Enum.uniq()} end)

    File.rm_rf!(dir)
    traces
  end

  # Every application of the build whose sources lie in the project and not in
  # a dependency: one for most projects, several for an umbrella.
  defp project_beams(project_path, build_path) do
    root = Path.expand(project_path) <> "/"

    for ebin <- Path.wildcard(Path.join(build_path, "lib/*/ebin")),
        beams = Path.wildcard(Path.join(ebin, "*.beam")),
        [first | _] <- [beams],
        String.starts_with?(BeamReader.source(first), root),
        beam <- beams,
        source = BeamReader.source(beam),
        File.regular?(source),
        do: {beam, source}
  end

  defp store(build_path, beams, hashes, previous, traces) do
    {modules, unreadable} = read_modules(beams)

    files =
      Map.new(hashes, fn {source, sha} ->
        events = Map.get(traces, source) || get_in(previous, [source, :events]) || []
        {source, %{sha: sha, events: events, modules: Map.get(modules, source, [])}}
      end)

    write(build_path, %{
      version: @version,
      compiled_at: DateTime.utc_now(),
      ebin_dirs: Path.wildcard(Path.join(build_path, "lib/*/ebin")),
      files: files,
      unreadable: unreadable
    })
  end

  defp read_modules(beams) do
    project_modules = MapSet.new(beams, fn {beam, _} -> BeamReader.module_of(beam) end)

    Enum.reduce(beams, {%{}, []}, fn {beam, source}, {modules, unreadable} ->
      case BeamReader.read(beam, project_modules) do
        {:ok, info} ->
          {Map.update(modules, source, [info], &[info | &1]), unreadable}

        {:error, reason} ->
          module = inspect(BeamReader.module_of(beam))
          {modules, [%{module: module, reason: reason} | unreadable]}
      end
    end)
  end

  defp write(build_path, records) do
    file = records_file(build_path)
    File.write!(file <> ".new", :erlang.term_to_binary(records, compressed: 1))
    File.rename!(file <> ".new", file)
  end

  defp sha(source),
    do: :crypto.hash(:sha256, File.read!(source)) |> Base.encode16(case: :lower)

  defp records_file(build_path), do: Path.join([build_path, @folder, "records.etf"])
  defp trace_dir(build_path), do: Path.join([build_path, @folder, "traces"])
end
