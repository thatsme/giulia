defmodule Giulia.Advisories do
  @moduledoc """
  Known vulnerabilities of the packages a project locks.

  The packages come from the project's `mix.lock` (`Giulia.Advisories.Lock`),
  the advisories from the OSV dump of the Hex ecosystem
  (`Giulia.Advisories.Database`). They are matched when asked
  (`Giulia.Advisories.Matcher`); no result is stored. Path dependencies, which
  cannot be matched, come from `mix.exs` (`Giulia.Advisories.MixFile`).

  Each advisory found also says which modules refer to the package
  (`Giulia.Advisories.Usage`) and which dependency brings it in
  (`Giulia.Advisories.Origin`).

  ## Status

    * `"vulnerable"`: an advisory affects a locked version. Nothing that is
      missing takes this back; it is listed in `reasons`.
    * `"clean"`: no advisory affects a package that was checked, and nothing
      is in `reasons`.
    * `"unknown"`: neither can be said, because of the `reasons`.

  `coverage` is `"full"` when every dependency was compared with the advisories,
  else `"partial"`. It qualifies the status and never changes it.
  """

  alias Giulia.Advisories.{Database, Dump, Lock, Matcher, MixFile, Origin, Usage}
  alias Giulia.Context.Indexer

  @type skipped :: %{
          app: String.t(),
          package: String.t() | nil,
          reason: Lock.skip_reason(),
          lock: String.t()
        }
  @type result :: %{
          checked: non_neg_integer(),
          skipped: [skipped()],
          findings: [Matcher.finding()],
          undetermined: [Matcher.finding()]
        }

  @doc """
  Match the lock `entries` against `index`. Only packages of the public Hex
  repository are matched: advisories name packages of that repository, and a
  package elsewhere can have the same name.
  """
  @spec check([Lock.entry()], Dump.index()) :: result()
  def check(entries, index) do
    {public, others} = Enum.split_with(entries, &(Lock.skip_reason(&1) == nil))
    matches = Enum.flat_map(public, &matches(&1, index))

    %{
      checked: length(public),
      skipped: Enum.map(others, &skipped/1),
      findings: for({:affected, finding} <- matches, do: finding),
      undetermined: for({:undetermined, finding} <- matches, do: finding)
    }
  end

  @doc """
  The audit of the project at `project_path`: status, coverage, what was found
  and what could not be checked. `database` is the answer of
  `Giulia.Advisories.Database.current/1`.
  """
  @spec audit(
          String.t(),
          {:ok, Database.current()} | {:error, Database.failure() | nil},
          DateTime.t()
        ) ::
          map()
  def audit(project_path, database \\ Database.current(), now \\ DateTime.utc_now()) do
    found = assess(project_path, database, now)
    explained = explain(found.result, found.lock, found.mix_files, project_path)

    %{
      status: found.status,
      reasons: found.reasons,
      coverage: found.coverage,
      packages_checked: found.result.checked,
      vulnerabilities: by_severity(explained.findings),
      undetermined: by_severity(explained.undetermined),
      skipped: found.skipped,
      unread_mix_files: found.unread,
      database: database_view(database, now)
    }
  end

  @type summary :: %{status: String.t(), coverage: String.t(), text: String.t()}

  @doc """
  The status of the project in one line: the number of advisories that `audit/3`
  lists as vulnerabilities, and what limits that answer. When the status is
  unknown the line gives the reasons and no number. Users and origins of the
  packages are not looked up.
  """
  @spec summary(
          String.t(),
          {:ok, Database.current()} | {:error, Database.failure() | nil},
          DateTime.t()
        ) :: summary()
  def summary(project_path, database \\ Database.current(), now \\ DateTime.utc_now()) do
    found = assess(project_path, database, now)

    text =
      [count(found) | Enum.map(found.reasons, & &1.detail)]
      |> Enum.concat(partial(found))
      |> Enum.join("; ")

    %{status: found.status, coverage: found.coverage, text: text}
  end

  defp count(%{status: "unknown"}), do: "unknown"

  defp count(%{status: "clean", result: result}),
    do: "no known vulnerability in #{number(result.checked, "package")}"

  defp count(%{result: %{findings: findings, checked: checked}}) do
    affected = findings |> Enum.uniq_by(&{&1.app, &1.lock}) |> length()
    vulnerabilities = number(length(findings), "known vulnerability", "known vulnerabilities")
    "#{vulnerabilities} in #{affected} of #{number(checked, "package")}"
  end

  defp partial(%{skipped: [], unread: []}), do: []

  defp partial(%{skipped: skipped, unread: unread}) do
    missing =
      for {[_ | _] = list, one, many} <- [
            {skipped, "dependency not checked", "dependencies not checked"},
            {unread, "mix.exs not read in full", "mix.exs files not read in full"}
          ],
          do: number(length(list), one, many)

    ["partial: " <> Enum.join(missing, ", ")]
  end

  defp number(count, one), do: number(count, one, one <> "s")
  defp number(1, one, _many), do: "1 #{one}"
  defp number(count, _one, many), do: "#{count} #{many}"

  defp assess(project_path, database, now) do
    lock = Lock.read(project_path)
    mix_files = mix_files(lock, project_path)
    {by_path, unread} = in_mix_files(mix_files)
    result = compare(lock, database)
    skipped = result.skipped ++ by_path
    reasons = lock_reasons(lock) ++ database_reasons(database, now) ++ undetermined(result)

    complete? =
      match?({:ok, _}, lock) and match?({:ok, _}, database) and skipped == [] and
        unread == []

    %{
      lock: lock,
      mix_files: mix_files,
      result: result,
      skipped: skipped,
      unread: unread,
      reasons: reasons,
      status: status(result.findings, reasons),
      coverage: if(complete?, do: "full", else: "partial")
    }
  end

  defp compare({:ok, entries}, {:ok, %{index: index}}), do: check(entries, index)

  # What would be skipped is known without a database.
  defp compare({:ok, entries}, {:error, _}), do: %{check(entries, %{}) | checked: 0}
  defp compare({:error, _}, _), do: check([], %{})

  # By folder: the project's own, and that of every other lock file whose
  # mix.exs the project's own does not lead to.
  defp mix_files(lock, project_path) do
    root = MixFile.read(project_path)

    for folder <- lock_folders(lock),
        folder != ".",
        Path.join(folder, "mix.exs") not in root.files,
        into: %{"." => root},
        do: {folder, MixFile.read(Path.join(project_path, folder))}
  end

  defp lock_folders({:ok, entries}),
    do: entries |> Enum.map(&Path.dirname(&1.lock)) |> Enum.uniq()

  defp lock_folders({:error, _}), do: []

  # The path dependencies, and the files whose list is not known in full.
  defp in_mix_files(mix_files) do
    paths =
      for {folder, mix} <- mix_files,
          %{path: path} = dependency when path != nil <- mix.dependencies do
        %{
          app: dependency.app,
          path: path,
          file: in_folder(folder, dependency.file),
          reason: :path
        }
      end

    unread =
      for {folder, mix} <- mix_files,
          %{file: file, reason: reason} <- mix.unread,
          do: %{file: in_folder(folder, file), reason: reason}

    {Enum.sort_by(paths, &{&1.app, &1.file}), Enum.sort_by(unread, & &1.file)}
  end

  defp in_folder(".", file), do: file
  defp in_folder(folder, file), do: Path.join(folder, file)

  # Only what was found is explained: it reads the records of the last compile.
  defp explain(%{findings: [], undetermined: []} = result, _lock, _mix_files, _project_path),
    do: result

  defp explain(result, {:ok, entries}, mix_files, project_path) do
    compiled = Usage.compiled(project_path)

    origins =
      for {lock, entries} <- Enum.group_by(entries, & &1.lock), into: %{} do
        {lock, origins(lock, entries, mix_files, project_path)}
      end

    explain = fn finding ->
      Map.merge(finding, %{
        used_by: Usage.of(compiled, finding.app, finding.lock),
        required_by: Origin.of(origins[finding.lock], finding.app)
      })
    end

    %{
      result
      | findings: Enum.map(result.findings, explain),
        undetermined: Enum.map(result.undetermined, explain)
    }
  end

  # The sources that the daemon fetched are those of the locked revision.
  defp origins("mix.lock", entries, mix_files, project_path) do
    folders = [Indexer.giulia_deps_path(project_path), Path.join(project_path, "deps")]
    Origin.new(entries, mix_files["."], folders)
  end

  defp origins(lock, entries, mix_files, project_path) do
    folder = Path.dirname(lock)
    path = Path.join(project_path, folder)
    mix = Map.get_lazy(mix_files, folder, fn -> MixFile.read(path) end)
    Origin.new(entries, mix, [Path.join(path, "deps")])
  end

  defp status([_ | _], _reasons), do: "vulnerable"
  defp status([], []), do: "clean"
  defp status([], _reasons), do: "unknown"

  defp lock_reasons({:ok, _}), do: []

  defp lock_reasons({:error, :no_lock}),
    do: [%{reason: "no_lock", detail: "the project has no mix.lock"}]

  defp lock_reasons({:error, {:unreadable_lock, message}}),
    do: [%{reason: "unreadable_lock", detail: message}]

  defp database_reasons({:error, nil}, _now),
    do: [%{reason: "no_database", detail: "this node has no advisory database"}]

  defp database_reasons({:error, failure}, _now),
    do: [%{reason: "no_database", detail: failure.reason}]

  defp database_reasons({:ok, current}, now) do
    if Database.stale?(current, now),
      do: [%{reason: "stale_database", detail: "last successful check: #{checked_at(current)}"}],
      else: []
  end

  defp checked_at(%{checked_at: nil}), do: "never"
  defp checked_at(%{checked_at: at}), do: DateTime.to_iso8601(at)

  defp undetermined(%{undetermined: []}), do: []

  defp undetermined(%{undetermined: advisories}) do
    detail = "#{number(length(advisories), "advisory", "advisories")} may affect a locked version"
    [%{reason: "undetermined_advisory", detail: detail}]
  end

  # Unscored ones first: how bad they are is not known.
  defp by_severity(findings),
    do: Enum.sort_by(findings, &{-(&1.severity.score || 11), &1.package, &1.ids})

  defp database_view({:error, failure}, _now), do: %{available: false, last_failure: failure}

  defp database_view({:ok, current}, now) do
    current
    |> Map.take([:records, :checked_at, :dump_date, :accepted])
    |> Map.merge(%{
      available: true,
      stale: Database.stale?(current, now),
      last_failure: current.failure
    })
  end

  defp matches(entry, index) do
    for {outcome, finding} <- Matcher.match(index, entry.package, entry.version),
        do: {outcome, Map.merge(finding, %{app: entry.app, lock: entry.lock})}
  end

  defp skipped(entry) do
    entry |> Map.take([:app, :package, :lock]) |> Map.put(:reason, Lock.skip_reason(entry))
  end
end
