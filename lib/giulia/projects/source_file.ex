defmodule Giulia.Projects.SourceFile do
  @moduledoc """
  The list of project sources on disk: `project_sources.json` in the daemon's
  data folder (`GIULIA_HOME`), a JSON list with one object per source.

  It is not a configuration file: those take part in the code digest, and a
  new project must not invalidate the cached graphs of the others.
  """

  alias Giulia.Projects.SourceRules

  @file_name "project_sources.json"

  @doc "The file's path in the daemon's data folder."
  @spec default_path() :: String.t()
  def default_path, do: Path.join(System.fetch_env!("GIULIA_HOME"), @file_name)

  @doc """
  The sources listed in `path`; none when the file does not exist. Every entry
  is checked again, as the file can be edited by hand.
  """
  @spec read(String.t()) :: {:ok, [SourceRules.source()]} | {:error, String.t()}
  def read(path) do
    with {:ok, text} <- File.read(path),
         {:ok, entries} when is_list(entries) <- Jason.decode(text),
         {:ok, sources} <- parse_all(entries) do
      {:ok, sources}
    else
      {:error, :enoent} -> {:ok, []}
      {:error, %Jason.DecodeError{} = e} -> unreadable(path, Exception.message(e))
      {:error, reason} when is_atom(reason) -> unreadable(path, :file.format_error(reason))
      {:error, message} when is_binary(message) -> unreadable(path, message)
      {:ok, _not_a_list} -> unreadable(path, "not a JSON list")
    end
  end

  @doc "Replace the list, through a temporary file renamed into place."
  @spec write(String.t(), [SourceRules.source()]) :: :ok | {:error, String.t()}
  def write(path, sources) do
    temporary = path <> ".tmp"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(temporary, Jason.encode!(sources, pretty: true)),
         :ok <- File.rename(temporary, path) do
      :ok
    else
      {:error, reason} -> {:error, "cannot write #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp parse_all(entries) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, sources} ->
      with %{"name" => name} <- entry,
           {:ok, source} <- SourceRules.parse(name, Map.delete(entry, "name")),
           false <- Enum.any?(sources, &same_name?(&1, source)) do
        {:cont, {:ok, sources ++ [source]}}
      else
        {:error, {:invalid, message}} -> {:halt, {:error, message}}
        true -> {:halt, {:error, "two sources with the same name"}}
        _ -> {:halt, {:error, "an entry without a name"}}
      end
    end)
  end

  defp same_name?(a, b), do: String.downcase(a.name) == String.downcase(b.name)

  defp unreadable(path, reason), do: {:error, "cannot read #{path}: #{reason}"}
end
