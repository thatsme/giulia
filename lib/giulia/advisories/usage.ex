defmodule Giulia.Advisories.Usage do
  @moduledoc """
  Which modules of a project refer to a package.

  What a module refers to comes from the compile of the last scan
  (`Giulia.Compiled.Records`), what belongs to a package from the module list in
  its `.app` file, never from the beginning of a name.

  The records are only as good as what they were made from. Compiled with
  another `mix.lock`, they say nothing. Every compiled file is compared with its
  hash in the records on each call, not with the index, which can be newer than
  the compile. One that differs has its references left out and is listed as stale. No reference found
  is then `"unknown"`; with every file up to date it is
  `"no_static_reference_found"`. That does not mean unused: a module named in
  the configuration or only at run time is not seen, nor are `.exs` files and the
  source files outside the compile paths (`elixirc_paths`), which are counted.

  A file inside them without a record is new. One in a path that only `:dev`
  compiles is not compiled here. Both are stale.

  When the last compile failed, an unknown answer says so, with the error and
  the versions that the project asks for and this daemon does not run
  (`Giulia.Context.Toolchain`).
  """

  alias Giulia.Compiled.Records
  alias Giulia.Context.{Indexer, ScanConfig, Toolchain}

  @lock "mix.lock"
  # Files read at the same time: on a folder shared from the host each read waits.
  @readers 16

  @type stale_file :: %{file: String.t(), reason: String.t()}
  @typedoc """
  `files` are the source files, relative to the project, with their references:
  what is referred to, the module that does, and the line where it is known.
  """
  @type compiled :: %{
          files: %{String.t() => [{module(), String.t() | nil, pos_integer() | nil}]},
          stale_files: [stale_file()],
          outside: non_neg_integer(),
          failure: String.t() | nil,
          build_path: String.t()
        }
  @type unknown :: {:unknown, String.t(), String.t()}
  @type usage :: %{
          status: String.t(),
          reason: String.t() | nil,
          detail: String.t() | nil,
          modules: [
            %{
              module: String.t() | nil,
              file: String.t(),
              lines: [pos_integer()] | nil,
              note: String.t() | nil,
              templates: [%{file: String.t(), line: pos_integer()}]
            }
          ],
          stale_files: [stale_file()]
        }

  @doc "The references of the project's last compile, as far as they still hold."
  @spec compiled(String.t()) :: {:ok, compiled()} | unknown()
  def compiled(project_path) do
    build_path = Indexer.giulia_build_path(project_path)

    failure = failure(build_path, project_path)

    with {:ok, records} <- records(build_path, failure),
         :ok <- same_lock(records, project_path) do
      {new, outside} = unrecorded(records, project_path)
      stale = stale_files(records, new, project_path)

      {:ok,
       %{
         files: unchanged(records, stale, project_path),
         stale_files: stale,
         outside: outside,
         failure: failure,
         build_path: build_path
       }}
    end
  end

  # A source file is left out with the template or resource it was compiled with.
  defp unchanged(records, stale, project_path) do
    stale = MapSet.new(stale, & &1.file)
    name = &Path.relative_to(&1, project_path)

    for {file, record} <- sources(records),
        not Enum.any?([file | Map.keys(record.resources)], &(name.(&1) in stale)),
        into: %{},
        do: {name.(file), references(record, project_path)}
  end

  @doc "The modules that refer to the package locked as `app` in the file `lock`."
  @spec of({:ok, compiled()} | unknown(), String.t(), String.t()) :: usage()
  def of({:unknown, reason, detail}, _app, _lock), do: unknown(reason, detail)

  def of({:ok, _compiled}, _app, lock) when lock != @lock,
    do: unknown("other_lock", "the project is compiled with the packages of its own #{@lock}")

  def of({:ok, compiled}, app, _lock) do
    case package_modules(compiled.build_path, app) do
      {:ok, modules} ->
        compiled.files |> users(modules) |> usage(compiled)

      :error ->
        detail = "#{app} is not in the build, which is made with MIX_ENV=test"
        unknown("not_built", detail)
    end
  end

  defp unknown(reason, detail, stale \\ []),
    do: %{status: "unknown", reason: reason, detail: detail, modules: [], stale_files: stale}

  defp usage([], %{stale_files: [], outside: outside}) do
    %{
      status: "no_static_reference_found",
      reason: nil,
      detail:
        "not seen: modules named in the configuration or only at run time, .exs files, " <>
          "and #{outside} source files outside the compile paths",
      modules: [],
      stale_files: []
    }
  end

  defp usage([], compiled) do
    detail = compiled.failure || "source files are not as they were compiled"
    unknown("stale_files", detail, compiled.stale_files)
  end

  defp usage(modules, compiled) do
    %{
      status: "references_found",
      reason: nil,
      detail: nil,
      modules: modules,
      stale_files: compiled.stale_files
    }
  end

  defp sources(records), do: Map.merge(records.files, records.moduleless)

  # As {target, module that refers to it, place}. The tracer sees no reference in
  # `@behaviour :erlang_module`: the behaviours come from the compiled modules.
  defp references(record, project_path) do
    traced =
      for {_kind, target, _name, _arity, caller, _function, line} <- record.events,
          do: {target, name(caller), line || :generated}

    behaviours =
      for %{module: module, behaviours: behaviours} <- Map.get(record, :modules, []),
          behaviour <- behaviours,
          do: {behaviour, module, :behaviour}

    traced ++ in_templates(record, project_path) ++ behaviours
  end

  defp in_templates(record, project_path) do
    for {target, caller, file, line} <- record.templates,
        do: {target, name(caller), %{file: Path.relative_to(file, project_path), line: line}}
  end

  defp name(nil), do: nil
  defp name(module), do: inspect(module)

  defp users(files, modules) do
    for {file, references} <- files, {target, user, place} <- references, target in modules do
      {{file, user}, place}
    end
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {{file, user}, places} -> user(file, user, places) end)
    |> Enum.sort_by(&{&1.file, &1.module})
  end

  defp user(file, module, places) do
    places = places |> Enum.uniq() |> Enum.sort()
    lines = Enum.filter(places, &is_integer/1)

    %{
      module: module,
      file: file,
      lines: if(lines == [], do: nil, else: lines),
      note: note(places, lines),
      templates: Enum.filter(places, &is_map/1)
    }
  end

  defp note(places, lines) do
    cond do
      :generated in places -> "generated code"
      lines == [] -> "behaviour"
      true -> nil
    end
  end

  # The atoms this creates are the names of modules that the compile loaded, of
  # the packages with an advisory.
  defp package_modules(build_path, app) do
    file = Path.join([build_path, "lib", app, "ebin", app <> ".app"])

    with {:ok, [{:application, _name, properties}]} <- :file.consult(file),
         modules when is_list(modules) <- properties[:modules] do
      {:ok, MapSet.new(modules)}
    else
      _ -> :error
    end
  end

  # ---------------------------------------------------------------------------
  # What still holds
  # ---------------------------------------------------------------------------

  defp records(build_path, failure) do
    case Records.load(build_path) do
      {:ok, records} ->
        {:ok, records}

      {:error, _reason} when failure != nil ->
        {:unknown, "compile_failed", failure}

      {:error, :none} ->
        {:unknown, "no_records", "no scan has compiled the project"}

      {:error, :other_version} ->
        {:unknown, "no_records", "the project was compiled by another version; scan it again"}
    end
  end

  defp failure(build_path, project_path) do
    with %{at: at, exit_code: exit_code, error: error} <- Records.failure(build_path) do
      mismatches = Toolchain.report(project_path).mismatches

      Enum.join(
        ["the last compile (#{DateTime.to_iso8601(at)}) failed with exit code #{exit_code}"] ++
          mismatches ++ List.wrap(error),
        "; "
      )
    end
  end

  defp same_lock(records, project_path) do
    if records.lock == Records.lock_hash(project_path),
      do: :ok,
      else: {:unknown, "changed_lock", "#{@lock} is not the one the project was compiled with"}
  end

  # The files on disk against the hashes in the records, read each time: a scan
  # can be newer than the last compile that succeeded, and a cached answer older
  # than an edit.
  defp stale_files(records, new, project_path) do
    recorded =
      records
      |> compiled_files()
      |> Task.async_stream(fn {file, sha} -> {file, reason(file, sha)} end,
        max_concurrency: @readers,
        timeout: :infinity
      )
      |> Enum.flat_map(fn
        {:ok, {_file, nil}} -> []
        {:ok, stale} -> [stale]
      end)

    (recorded ++ mix_files(records) ++ new_templates(records) ++ new)
    |> Enum.map(fn {file, reason} ->
      %{file: Path.relative_to(file, project_path), reason: reason}
    end)
    |> Enum.sort_by(& &1.file)
  end

  # Each source file, and what it was compiled with.
  defp compiled_files(records) do
    for {file, record} <- sources(records),
        entry <- [{file, record.sha} | Map.to_list(record.resources)],
        uniq: true,
        do: entry
  end

  # A template beside the compiled ones may be one that the next compile adds.
  defp new_templates(records) do
    for file <- Records.template_files(records) -- records.template_files, do: {file, "new"}
  end

  # Another mix.exs can compile other paths.
  defp mix_files(records) do
    for {folder, %{mix_file: hash}} <- records.apps,
        file = Path.join(folder, "mix.exs"),
        reason = reason(file, hash),
        do: {file, reason}
  end

  # The source files without a record: those the project compiles, with the
  # reason, and the number of the others.
  defp unrecorded(records, project_path) do
    recorded = sources(records)
    folders = app_folders(records, Path.expand(project_path))
    new = folders |> Enum.flat_map(&elem(&1, 1)) |> without_record(recorded)
    not_compiled = (folders |> Enum.flat_map(&only_dev/1) |> without_record(recorded)) -- new

    others =
      Enum.filter(
        Indexer.source_files(project_path) -- (new ++ not_compiled),
        &(Path.extname(&1) == ".ex" and not is_map_key(recorded, &1))
      )

    {Enum.map(new, &{&1, "new"}) ++ Enum.map(not_compiled, &{&1, "not_compiled"}), length(others)}
  end

  defp only_dev({folder, _paths}),
    do: Enum.map(ScanConfig.compile_coverage(folder).missing_paths, &Path.join(folder, &1))

  defp without_record(paths, recorded) do
    paths
    |> Enum.flat_map(fn path ->
      if File.regular?(path), do: [path], else: Path.wildcard(Path.join(path, "**/*.ex"))
    end)
    |> Enum.uniq()
    |> Enum.reject(&is_map_key(recorded, &1))
  end

  # An application of which nothing was compiled, such as one added to an
  # umbrella since, is taken to have the paths Mix gives it by default.
  defp app_folders(records, root) do
    apps = Map.new(records.apps, fn {folder, app} -> {folder, app.compile_paths} end)

    folders =
      if apps == %{} or is_map_key(apps, root) do
        [root]
      else
        for parent <- apps |> Map.keys() |> Enum.map(&Path.dirname/1) |> Enum.uniq(),
            mix_file <- Path.wildcard(Path.join(parent, "*/mix.exs")),
            do: Path.dirname(mix_file)
      end

    folders |> Map.new(&{&1, [Path.join(&1, "lib")]}) |> Map.merge(apps)
  end

  defp reason(file, sha) do
    case Records.file_hash(file) do
      {:ok, ^sha} -> nil
      {:ok, _new} when sha == nil -> "new"
      {:ok, _other} -> "changed"
      {:error, _} when sha == nil -> nil
      {:error, _} -> "deleted"
    end
  end
end
