defmodule Giulia.Advisories.Matcher do
  @moduledoc """
  Decides which advisories affect a locked version, by the rules of the OSV
  schema.

  A version is affected when a record lists it or one of its SEMVER ranges
  holds it. The records of one advisory can disagree; one that matches is
  enough, and the finding names those that did.

  An advisory is undetermined when something in it that cannot be read could
  change the answer for this version: a bound that is not a version, unless
  the bounds around it settle the answer, or an entry that names affected
  versions only by Git commit or in an unknown range type and lists none.
  """

  alias Giulia.Advisories.{Dump, Severity}

  @type outcome :: :affected | :undetermined
  @type finding :: %{
          required(:package) => String.t(),
          required(:version) => String.t(),
          required(:ids) => [String.t()],
          required(:matched_by) => [String.t()],
          required(:summary) => String.t() | nil,
          required(:url) => String.t() | nil,
          required(:severity) => Severity.t(),
          required(:fixed_in) => [String.t()],
          optional(:app) => String.t(),
          optional(:lock) => String.t()
        }

  @doc "The advisories of `index` that affect, or could affect, `package` at `version`."
  @spec match(Dump.index(), String.t(), String.t()) :: [{outcome(), finding()}]
  def match(index, package, version) do
    locked = parse(version)

    for advisory <- Map.get(index, package, []),
        outcomes = Enum.map(advisory.records, &{record_outcome(&1, version, locked), &1}),
        outcome = outcomes |> Enum.map(&elem(&1, 0)) |> strongest(),
        outcome != :unaffected do
      records = for {^outcome, record} <- outcomes, do: record
      {outcome, finding(advisory, records, package, version, locked)}
    end
  end

  defp finding(advisory, [first | _] = records, package, version, locked) do
    %{
      package: package,
      version: version,
      ids: advisory.ids,
      matched_by: Enum.map(records, & &1.id),
      summary: first.summary,
      url: first.url,
      severity: advisory.severity,
      fixed_in: fixed_in(records, locked)
    }
  end

  # The nearest fixed version after the locked one, per record.
  defp fixed_in(_records, :error), do: []

  defp fixed_in(records, {:ok, locked}) do
    records
    |> Enum.flat_map(fn record ->
      for(
        %{ranges: ranges} <- record.affected,
        %{"type" => "SEMVER", "events" => events} <- ranges,
        %{"fixed" => fixed} <- events,
        {:ok, bound} <- [parse(fixed)],
        Version.compare(bound, locked) == :gt,
        do: bound
      )
      |> Enum.sort(Version)
      |> Enum.take(1)
    end)
    |> Enum.sort(Version)
    |> Enum.map(&to_string/1)
    |> Enum.uniq()
  end

  defp record_outcome(record, version, locked),
    do: record.affected |> Enum.map(&entry_outcome(&1, version, locked)) |> strongest()

  defp entry_outcome(%{versions: versions, ranges: ranges}, version, locked) do
    semver = Enum.filter(ranges, &(&1["type"] == "SEMVER"))

    cond do
      version in versions ->
        :affected

      semver != [] ->
        semver |> Enum.map(&range_outcome(&1["events"] || [], locked)) |> strongest()

      versions != [] ->
        :unaffected

      true ->
        :undetermined
    end
  end

  defp strongest(outcomes) do
    Enum.find([:affected, :undetermined], :unaffected, &(&1 in outcomes))
  end

  # The last bound the version has reached decides. A bound that cannot be
  # compared with the version is left out, and matters only when it would say
  # otherwise and the bound after it is not reached for certain.
  defp range_outcome(_events, :error), do: :undetermined

  defp range_outcome(events, {:ok, locked}) do
    bounds = Enum.map(events, &bound(&1, locked))

    settled =
      bounds
      |> Enum.filter(&(&1.reached == true))
      |> Enum.sort(&(Version.compare(&1.at, &2.at) != :gt))
      |> List.last(%{effect: :unaffected})

    if bounds |> Enum.zip(tl(bounds ++ [nil])) |> Enum.any?(&could_change?(&1, settled.effect)),
      do: :undetermined,
      else: settled.effect
  end

  defp could_change?({%{reached: :unknown} = bound, next}, settled),
    do: bound.effect != settled and not match?(%{reached: true}, next)

  defp could_change?(_, _settled), do: false

  defp bound(%{"introduced" => "0"}, _locked),
    do: %{effect: :affected, reached: true, at: Version.parse!("0.0.0-0")}

  defp bound(%{"introduced" => at}, locked), do: bound(:affected, at, locked, [:eq, :gt])
  defp bound(%{"fixed" => at}, locked), do: bound(:unaffected, at, locked, [:eq, :gt])
  defp bound(%{"last_affected" => at}, locked), do: bound(:unaffected, at, locked, [:gt])
  defp bound(_unknown_event, _locked), do: %{effect: :undetermined, reached: :unknown, at: nil}

  defp bound(effect, at, locked, reached_when) do
    case compare(locked, at) do
      {:ok, order, at} -> %{effect: effect, reached: order in reached_when, at: at}
      :error -> %{effect: effect, reached: :unknown, at: nil}
    end
  end

  # "3.0" is not a version, but 2.9.1 is before it and 3.1.0 after it whatever
  # was meant; only the versions 3.0.x cannot be placed.
  defp compare(locked, at) do
    with :error <- parse(at),
         [_ | _] = parts <- numbers(at),
         given = Enum.take([locked.major, locked.minor], length(parts)),
         true <- given != parts do
      order = if given > parts, do: :gt, else: :lt
      {:ok, order, Version.parse!(Enum.join(Enum.take(parts ++ [0, 0], 3), "."))}
    else
      {:ok, bound} -> {:ok, Version.compare(locked, bound), bound}
      _ -> :error
    end
  end

  defp numbers(text) do
    if Regex.match?(~r/\A(0|[1-9]\d{0,8})(\.(0|[1-9]\d{0,8}))?\z/, text),
      do: text |> String.split(".") |> Enum.map(&String.to_integer/1),
      else: []
  end

  defp parse(text) when is_binary(text), do: Version.parse(text)
  defp parse(_), do: :error
end
