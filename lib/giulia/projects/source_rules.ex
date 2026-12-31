defmodule Giulia.Projects.SourceRules do
  @moduledoc """
  What a project source may contain: its name (a folder directly under the
  projects root), the address of its GitHub repository and, optionally, the
  branch to follow and the name of the token to read it with. Everything is
  checked before Git is given any of it. A paused source has no files until it
  is resumed.
  """

  alias Giulia.Projects.{Credentials, Git}

  @host "https://github.com/"
  @address ~r{\Ahttps://github\.com/([A-Za-z0-9][A-Za-z0-9_-]*)/([A-Za-z0-9._-]+?)(?:\.git)?\z}
  @name ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,99}\z/
  @max_branch_bytes 200
  @fields ~w(url branch credential adopt)

  @type source :: %{
          name: String.t(),
          url: String.t(),
          branch: String.t() | nil,
          credential: String.t() | nil,
          paused: boolean()
        }
  @type invalid :: {:error, {:invalid, String.t()}}

  @doc "The address every repository address starts with."
  @spec host() :: String.t()
  def host, do: @host

  @doc """
  The source `name` described by the JSON object `fields`, its address in the
  form `https://github.com/<owner>/<repository>.git`.
  """
  @spec parse(term(), term()) :: {:ok, source()} | invalid()
  def parse(name, fields) when is_map(fields) do
    with :ok <- check_name(name),
         :ok <- check_fields(fields),
         {:ok, url} <- address(fields["url"]),
         :ok <- check_branch(fields["branch"]),
         :ok <- check_credential(fields["credential"]) do
      {:ok,
       %{
         name: name,
         url: url,
         branch: fields["branch"],
         credential: fields["credential"],
         paused: false
       }}
    end
  end

  def parse(_name, _fields), do: invalid("a source is a JSON object with a url")

  @doc "The source of one entry of a list on disk or of a saved one, as `entry/1` gives it."
  @spec parse_entry(term()) :: {:ok, source()} | invalid()
  def parse_entry(%{"name" => name} = entry) do
    {paused, fields} = entry |> Map.delete("name") |> Map.pop("paused", false)

    with {:ok, source} <- parse(name, fields) do
      if is_boolean(paused),
        do: {:ok, %{source | paused: paused}},
        else: invalid("paused must be true or false")
    end
  end

  def parse_entry(_entry), do: invalid("an entry without a name")

  @doc "The entry of `source` in a list; `paused` is there only when true."
  @spec entry(map()) :: map()
  def entry(source) do
    entry = Map.take(source, [:name, :url, :branch, :credential])
    if source.paused, do: Map.put(entry, :paused, true), else: entry
  end

  @doc "True when both addresses name the same repository; GitHub ignores letter case."
  @spec same_repository?(String.t(), String.t()) :: boolean()
  def same_repository?(a, b), do: String.downcase(a) == String.downcase(b)

  defp check_name(name) do
    if is_binary(name) and name =~ @name,
      do: :ok,
      else:
        invalid(
          "the name must start with a letter or digit and hold only letters, digits, " <>
            "'.', '_' and '-', at most 100"
        )
  end

  defp check_fields(%{"adopt" => value}) when value not in [nil, false],
    do: invalid("adopt is not supported: the project folder must not exist yet")

  defp check_fields(fields) do
    case Map.keys(fields) -- @fields do
      [] -> :ok
      _unknown -> invalid("unknown field; accepted: url, branch, credential")
    end
  end

  defp address(url) when is_binary(url) do
    case Regex.run(@address, url, capture: :all_but_first) do
      [owner, repository] when repository not in [".", "..", ".git"] ->
        {:ok, "#{@host}#{owner}/#{repository}.git"}

      _ ->
        invalid("url must be https://github.com/<owner>/<repository>")
    end
  end

  defp address(_url), do: invalid("url is required")

  defp check_branch(nil), do: :ok

  defp check_branch(branch) when is_binary(branch) do
    if String.printable?(branch) and byte_size(branch) in 1..@max_branch_bytes and
         not String.starts_with?(branch, "-") and Git.valid_branch?(branch),
       do: :ok,
       else: invalid("branch is not a valid branch name")
  end

  defp check_branch(_branch), do: invalid("branch must be a string")

  defp check_credential(nil), do: :ok
  defp check_credential(name), do: Credentials.check_name(name)

  defp invalid(message), do: {:error, {:invalid, message}}
end
