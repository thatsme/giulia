defmodule Giulia.Advisories.Dump do
  @moduledoc """
  Reads the OSV dump of the Hex ecosystem: a zip file with one JSON record per
  advisory (https://ossf.github.io/osv-schema/).

  The index holds, per package of the Hex ecosystem, its advisories. One
  vulnerability is often published twice, by the Erlang Ecosystem Foundation
  and by GitHub: records joined by an id or an alias are one advisory with
  several records. Withdrawn records are left out before that, so they neither
  report nor hide anything.
  """

  alias Giulia.Advisories.Severity

  @ecosystem "Hex"
  # The records of a dump unpack to about 4 MB.
  @max_unpacked_bytes 200_000_000

  @type affected :: %{ranges: [map()], versions: [String.t()]}
  @type record :: %{
          id: String.t(),
          aliases: [String.t()],
          summary: String.t() | nil,
          url: String.t() | nil,
          vectors: [String.t()],
          affected: [affected()]
        }
  @type advisory :: %{ids: [String.t()], severity: Severity.t(), records: [record()]}
  @type index :: %{String.t() => [advisory()]}
  @type t :: %{records: pos_integer(), index: index()}

  @doc "Read the zip file `binary`. Every record has to be readable."
  @spec parse(binary()) :: {:ok, t()} | {:error, String.t()}
  def parse(binary) do
    with {:ok, files} <- unpack(binary),
         {:ok, records} <- decode(files) do
      case index(records) do
        index when index == %{} -> {:error, "no advisory for a Hex package in it"}
        index -> {:ok, %{records: length(records), index: index}}
      end
    end
  end

  defp unpack(binary) do
    with {:ok, [_comment | files]} <- :zip.list_dir(binary),
         true <- unpacked_size(files) <= @max_unpacked_bytes,
         {:ok, files} <- :zip.unzip(binary, [:memory]) do
      {:ok, files}
    else
      false -> {:error, "unpacks to more than #{@max_unpacked_bytes} bytes"}
      {:error, reason} -> {:error, "not a readable zip file: #{inspect(reason)}"}
    end
  end

  # {:zip_file, name, file_info, comment, offset, compressed_size}
  defp unpacked_size(files) do
    files
    |> Enum.map(fn file -> file |> elem(2) |> File.Stat.from_record() |> Map.fetch!(:size) end)
    |> Enum.sum()
  end

  defp decode(files) do
    Enum.reduce_while(files, {:ok, []}, fn {name, text}, {:ok, records} ->
      case Jason.decode(text) do
        {:ok, %{"id" => id} = record} when is_binary(id) -> {:cont, {:ok, [record | records]}}
        _ -> {:halt, {:error, "#{name} is not an OSV record"}}
      end
    end)
  end

  defp index(records) do
    records
    |> Enum.reject(& &1["withdrawn"])
    |> Enum.flat_map(&per_package/1)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {package, records} -> {package, advisories(records)} end)
  end

  defp per_package(record) do
    for(
      %{"package" => %{"ecosystem" => @ecosystem, "name" => name}} = affected <-
        record["affected"] || [],
      do: {name, %{ranges: affected["ranges"] || [], versions: affected["versions"] || []}}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {name, affected} -> {name, record(record, affected)} end)
  end

  defp record(record, affected) do
    %{
      id: record["id"],
      aliases: record["aliases"] || [],
      summary: record["summary"],
      url: url(record["references"] || []),
      vectors: for(%{"score" => vector} <- record["severity"] || [], do: vector),
      affected: affected
    }
  end

  defp url(references) do
    reference = Enum.find(references, List.first(references), &(&1["type"] == "ADVISORY"))
    reference && reference["url"]
  end

  defp advisories(records) do
    records
    |> Enum.reduce([], &join/2)
    |> Enum.map(fn {ids, records} ->
      %{
        ids: Enum.sort(ids),
        severity: records |> Enum.flat_map(& &1.vectors) |> Severity.of(),
        records: Enum.sort_by(records, & &1.id)
      }
    end)
    |> Enum.sort_by(& &1.ids)
  end

  # A record can join groups that were apart until now.
  defp join(record, groups) do
    ids = MapSet.new([record.id | record.aliases])

    {same, others} =
      Enum.split_with(groups, fn {known, _} -> not MapSet.disjoint?(known, ids) end)

    [
      Enum.reduce(same, {ids, [record]}, fn {known, records}, {ids, all} ->
        {MapSet.union(ids, known), records ++ all}
      end)
      | others
    ]
  end
end
