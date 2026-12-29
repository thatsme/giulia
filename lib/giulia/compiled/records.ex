defmodule Giulia.Compiled.Records do
  @moduledoc """
  The compiler's view of a project, stored beside its build.

  `mix_compile/3` runs the project's `mix compile` with a tracer
  (`priv/call_tracer.ex`) and stores, per source file, the content hash, what
  the tracer saw and what the compiled modules hold
  (`Giulia.Compiled.BeamReader`), and once the hash of the `mix.lock` it was
  compiled with, the templates and other `@external_resource` files each source
  file was compiled with, the `elixirc_paths` of each application, and what the tracer saw
  in files that have no module of their own. `Giulia.Advisories.Usage` reads which modules refer to a
  package from them; `Giulia.Compiled.Comparison` compares them with the graph.
  See `docs/plans/compiled-call-records.md`.

  The compile's outcome is what it would be without the records:

    * a compile that fails with the tracer is repeated without it, and that
      second outcome is returned;
    * a failure to store records is logged and leaves the outcome alone.

  Mix recompiles only what changed, and an up-to-date build traces nothing. A
  source file with no record for its present content (a build older than the
  records) therefore forces one full compile. A failed compile leaves the
  stored records as they were and is kept beside them (`failure/1`) until one
  succeeds.
  """

  alias Giulia.Compiled.BeamReader

  require Logger

  @version 5
  @folder "call_records"
  @templates [".heex", ".eex", ".leex"]
  @untraced %{events: [], templates: [], resources: %{}}
  @nothing %{files: %{}, moduleless: %{}, apps: %{}}

  @type file_record :: %{
          sha: String.t(),
          events: [tuple()],
          templates: [{target :: module(), caller :: module(), String.t(), pos_integer()}],
          resources: %{String.t() => String.t() | nil},
          modules: [BeamReader.module_info()]
        }
  @type t :: %{
          version: pos_integer(),
          compiled_at: DateTime.t(),
          lock: String.t() | nil,
          ebin_dirs: [String.t()],
          files: %{String.t() => file_record()},
          moduleless: %{String.t() => map()},
          apps: %{(folder :: String.t()) => %{mix_file: String.t(), compile_paths: [String.t()]}},
          template_files: [String.t()],
          unreadable: [%{module: String.t(), reason: term()}]
        }

  @type failure :: %{at: DateTime.t(), exit_code: non_neg_integer(), error: String.t() | nil}

  @doc """
  Run `mix compile` for the project with `env` and return its output and exit
  code. `build_path` is the `MIX_BUILD_PATH` of `env`.
  """
  @spec mix_compile(String.t(), String.t(), [{String.t(), String.t()}]) ::
          {String.t(), non_neg_integer()}
  def mix_compile(project_path, build_path, env) do
    outcome = compile(project_path, build_path, env)
    keep_outcome(outcome, project_path, fn -> note_failure(outcome, build_path) end)
  end

  @doc "The last compile at `build_path` if it failed, else `nil`."
  @spec failure(String.t()) :: failure() | nil
  def failure(build_path) do
    case File.read(failure_file(build_path)) do
      {:ok, binary} -> :erlang.binary_to_term(binary)
      {:error, _reason} -> nil
    end
  end

  defp note_failure({_output, 0} = outcome, build_path) do
    _ = File.rm(failure_file(build_path))
    outcome
  end

  defp note_failure({output, exit_code} = outcome, build_path) do
    # The error itself, not the lines that Mix prints around it.
    error =
      case Regex.run(~r/^\*\* \(.+$/m, output) do
        [line] -> String.slice(line, 0, 300)
        nil -> nil
      end

    failure = %{at: DateTime.utc_now(), exit_code: exit_code, error: error}
    File.mkdir_p!(Path.dirname(failure_file(build_path)))
    File.write!(failure_file(build_path), :erlang.term_to_binary(failure))
    outcome
  end

  defp compile(project_path, build_path, env) do
    previous = previous(build_path)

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

  @doc "The hash of the project's `mix.lock` as the records hold it, `nil` without one."
  @spec lock_hash(String.t()) :: String.t() | nil
  def lock_hash(project_path) do
    case file_hash(Path.join(project_path, "mix.lock")) do
      {:ok, hash} -> hash
      {:error, _reason} -> nil
    end
  end

  @doc "The content hash of a file, as the records hold it."
  @spec file_hash(String.t()) :: {:ok, String.t()} | {:error, File.posix()}
  def file_hash(file) do
    with {:ok, content} <- File.read(file),
         do: {:ok, :sha256 |> :crypto.hash(content) |> Base.encode16(case: :lower)}
  end

  @doc "The templates on disk in the folders of those that the sources were compiled with."
  @spec template_files(%{files: map(), moduleless: map()}) :: [String.t()]
  def template_files(records) do
    folders =
      for {_file, record} <- Enum.concat(records.files, records.moduleless),
          {resource, _sha} <- record.resources,
          Path.extname(resource) in @templates,
          uniq: true,
          do: Path.dirname(resource)

    for folder <- folders,
        {:ok, names} <- [File.ls(folder)],
        name <- names,
        Path.extname(name) in @templates,
        do: Path.join(folder, name)
  end

  # Whatever goes wrong with the records is reported and must not turn a good
  # compile into a failed one.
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

  defp previous(build_path) do
    case load(build_path) do
      {:ok, records} -> records
      {:error, _reason} -> @nothing
    end
  end

  defp store_or_force(project_path, build_path, env, previous, traces, outcome) do
    beams = project_beams(project_path, build_path)
    hashes = Map.new(beams, fn {_beam, source} -> {source, sha(source)} end)

    if Enum.all?(hashes, fn {source, sha} -> recorded?(source, sha, previous.files, traces) end) do
      store(project_path, build_path, beams, hashes, previous, traces)
      outcome
    else
      force(project_path, build_path, env, outcome)
    end
  end

  # Mix does not compile a source again for a template that it does not declare
  # as an external resource.
  defp recorded?(source, sha, previous, traces) do
    is_map_key(traces.events, source) or
      case previous do
        %{^source => %{sha: ^sha, resources: resources}} -> Enum.all?(resources, &unchanged?/1)
        _ -> false
      end
  end

  defp unchanged?({file, sha}) do
    case file_hash(file) do
      {:ok, now} -> now == sha
      {:error, _reason} -> sha == nil
    end
  end

  # What a forced compile does not trace has nothing to trace: it is stored
  # with no events, and does not force again.
  defp force(project_path, build_path, env, outcome) do
    case traced_compile(project_path, build_path, env, ["--force"]) do
      {_output, 0} ->
        beams = project_beams(project_path, build_path)
        hashes = Map.new(beams, fn {_beam, source} -> {source, sha(source)} end)
        store(project_path, build_path, beams, hashes, @nothing, take_traces(build_path))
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

    events =
      dir
      |> read_terms("*.trace")
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Map.new(fn {file, traces} -> {file, join(traces)} end)

    traces = %{events: events, compile_paths: dir |> read_terms("*.paths") |> Map.new()}
    File.rm_rf!(dir)
    traces
  end

  defp join(traces) do
    for key <- [:events, :templates, :resources],
        into: %{},
        do: {key, traces |> Enum.flat_map(& &1[key]) |> Enum.uniq()}
  end

  defp read_terms(dir, pattern) do
    for file <- dir |> Path.join(pattern) |> Path.wildcard(),
        do: file |> File.read!() |> :erlang.binary_to_term()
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

  defp store(project_path, build_path, beams, hashes, previous, traces) do
    {modules, unreadable} = read_modules(beams)

    files =
      Map.new(hashes, fn {source, sha} ->
        record =
          traced(traces.events[source], project_path) || previous.files[source] || @untraced

        {source, Map.merge(record, %{sha: sha, modules: Map.get(modules, source, [])})}
      end)

    moduleless = moduleless(project_path, hashes, previous, traces)

    records = %{
      version: @version,
      compiled_at: DateTime.utc_now(),
      lock: lock_hash(project_path),
      ebin_dirs: Path.wildcard(Path.join(build_path, "lib/*/ebin")),
      files: files,
      moduleless: moduleless,
      apps: apps(project_path, previous, traces),
      unreadable: unreadable
    }

    write(build_path, Map.put(records, :template_files, template_files(records)))
  end

  # The files are hashed when the source is compiled and not at a later compile
  # that left it alone: Mix does not know of a template that is not declared as
  # an external resource. The daemon's copy of the dependencies is outside the
  # project and does not change without mix.lock.
  defp traced(nil, _project_path), do: nil

  defp traced(trace, project_path) do
    root = Path.expand(project_path) <> "/"

    resources =
      for file <- trace.resources, String.starts_with?(file, root), into: %{} do
        case file_hash(file) do
          {:ok, sha} -> {file, sha}
          {:error, _reason} -> {file, nil}
        end
      end

    templates = Enum.filter(trace.templates, &is_map_key(resources, elem(&1, 2)))
    %{events: trace.events, templates: templates, resources: resources}
  end

  # An unchanged one is not compiled again, so not traced: its record is kept.
  defp moduleless(project_path, hashes, previous, traces) do
    root = Path.expand(project_path) <> "/"

    kept =
      for {file, %{sha: sha} = record} <- previous.moduleless,
          file_hash(file) == {:ok, sha},
          into: %{},
          do: {file, record}

    traced =
      for {file, trace} <- traces.events,
          String.starts_with?(file, root),
          {:ok, sha} <- [file_hash(file)],
          into: %{},
          do: {file, Map.put(traced(trace, project_path), :sha, sha)}

    kept |> Map.merge(traced) |> Map.drop(Map.keys(hashes))
  end

  # An application of which nothing was compiled keeps its paths: Mix compiles
  # all of it again when its mix.exs changes.
  defp apps(project_path, previous, traces) do
    root = Path.expand(project_path)
    kept = Map.new(previous.apps, fn {folder, app} -> {folder, app.compile_paths} end)

    for {folder, paths} <- Map.merge(kept, traces.compile_paths),
        folder == root or String.starts_with?(folder, root <> "/"),
        {:ok, hash} <- [file_hash(Path.join(folder, "mix.exs"))],
        into: %{},
        do: {folder, %{mix_file: hash, compile_paths: paths}}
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

  defp sha(source) do
    {:ok, hash} = file_hash(source)
    hash
  end

  defp records_file(build_path), do: Path.join([build_path, @folder, "records.etf"])
  defp failure_file(build_path), do: Path.join([build_path, @folder, "failure.etf"])
  defp trace_dir(build_path), do: Path.join([build_path, @folder, "traces"])
end
