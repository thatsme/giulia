defmodule Giulia.Advisories do
  @moduledoc """
  Known vulnerabilities of the packages a project locks.

  The packages come from the project's `mix.lock` (`Giulia.Advisories.Lock`),
  the advisories from the OSV dump of the Hex ecosystem
  (`Giulia.Advisories.Database`). They are matched when asked
  (`Giulia.Advisories.Matcher`); no result is stored.
  """

  alias Giulia.Advisories.{Dump, Lock, Matcher}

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

  defp matches(entry, index) do
    for {outcome, finding} <- Matcher.match(index, entry.package, entry.version),
        do: {outcome, Map.merge(finding, %{app: entry.app, lock: entry.lock})}
  end

  defp skipped(entry) do
    entry |> Map.take([:app, :package, :lock]) |> Map.put(:reason, Lock.skip_reason(entry))
  end
end
