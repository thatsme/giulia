defmodule Giulia.Test.OsvDump do
  @moduledoc "Builds OSV records and dumps of them, in the format of the Hex dump."

  @doc "One record for `package` with the SEMVER `events`; `fields` replace top-level ones."
  @spec record(String.t(), String.t(), [map()], map()) :: map()
  def record(id, package, events, fields \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "summary" => "summary of #{id}",
        "references" => [%{"type" => "ADVISORY", "url" => "https://example.com/#{id}"}],
        "affected" => [entry(package, %{"ranges" => [%{"type" => "SEMVER", "events" => events}]})]
      },
      fields
    )
  end

  @doc "An element of `affected`."
  @spec entry(String.t(), map(), String.t()) :: map()
  def entry(package, fields, ecosystem \\ "Hex"),
    do: Map.merge(%{"package" => %{"ecosystem" => ecosystem, "name" => package}}, fields)

  @spec zip([map()]) :: binary()
  def zip(records), do: zip_files(for r <- records, do: {r["id"] <> ".json", Jason.encode!(r)})

  @spec zip_files([{String.t(), binary()}]) :: binary()
  def zip_files(files) do
    files = for {name, text} <- files, do: {String.to_charlist(name), text}
    {:ok, {_name, binary}} = :zip.create(~c"all.zip", files, [:memory])
    binary
  end

  @spec index([map()]) :: Giulia.Advisories.Dump.index()
  def index(records) do
    {:ok, %{index: index}} = records |> zip() |> Giulia.Advisories.Dump.parse()
    index
  end
end
