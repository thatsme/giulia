defmodule Giulia.Advisories do
  @moduledoc """
  Known vulnerabilities of the packages a project locks.

  The packages come from the project's `mix.lock` (`Giulia.Advisories.Lock`),
  the advisories from the OSV dump of the Hex ecosystem
  (`Giulia.Advisories.Database`). They are matched when asked
  (`Giulia.Advisories.Matcher`); no result is stored. Path dependencies, which
  cannot be matched, come from `mix.exs` (`Giulia.Advisories.MixFile`).

  ## Status

    * `"vulnerable"`: an advisory affects a locked version. Nothing that is
      missing takes this back; it is listed in `reasons`.
    * `"clean"`: no advisory affects a package that was checked, and nothing
      is in `reasons`.
    * `"unknown"`: neither can be said, because of the `reasons`.

  `coverage` is `"full"` when every dependency was compared with the advisories,
  else `"partial"`. It qualifies the status and never changes it.
  """

  alias Giulia.Advisories.{Database, Dump, Lock, Matcher, MixFile}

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
    lock = Lock.read(project_path)
    in_mix_files = MixFile.path_dependencies(project_path)
    result = compare(lock, database)
    skipped = result.skipped ++ Enum.map(in_mix_files.paths, &Map.put(&1, :reason, :path))
    reasons = lock_reasons(lock) ++ database_reasons(database, now) ++ undetermined(result)

    complete? =
      match?({:ok, _}, lock) and match?({:ok, _}, database) and skipped == [] and
        in_mix_files.unread == []

    %{
      status: status(result.findings, reasons),
      reasons: reasons,
      coverage: if(complete?, do: "full", else: "partial"),
      packages_checked: result.checked,
      vulnerabilities: by_severity(result.findings),
      undetermined: by_severity(result.undetermined),
      skipped: skipped,
      unread_mix_files: in_mix_files.unread,
      database: database_view(database, now)
    }
  end

  defp compare({:ok, entries}, {:ok, %{index: index}}), do: check(entries, index)

  # What would be skipped is known without a database.
  defp compare({:ok, entries}, {:error, _}), do: %{check(entries, %{}) | checked: 0}
  defp compare({:error, _}, _), do: check([], %{})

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
    detail = "#{length(advisories)} advisories may affect a locked version"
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
