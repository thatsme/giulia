defmodule Giulia.Projects.Credentials do
  @moduledoc """
  The access tokens of private repositories: `git_credentials.json` in the
  daemon's data folder (`GIULIA_HOME`), a JSON object of token by name,
  readable by its owner only.

  A token is written once and read only for a Git command
  (`Giulia.Projects.Git`). No function here returns one except `fetch/2`, and
  no error message repeats a part of the file.
  """

  alias Giulia.Projects.Token

  @file_name "git_credentials.json"
  @name ~r/\A[a-z0-9][a-z0-9_-]{0,39}\z/

  @doc "The file's path in the daemon's data folder."
  @spec default_path() :: String.t()
  def default_path, do: Path.join(System.fetch_env!("GIULIA_HOME"), @file_name)

  @doc "Whether `name` can name a token."
  @spec check_name(term()) :: :ok | {:error, {:invalid, String.t()}}
  def check_name(name) do
    if is_binary(name) and name =~ @name,
      do: :ok,
      else:
        {:error,
         {:invalid,
          "a token name holds lower-case letters, digits, '_' and '-', starts with a letter " <>
            "or digit, and has at most 40 characters"}}
  end

  @doc "The names of the stored tokens, sorted."
  @spec names(String.t()) :: {:ok, [String.t()]} | {:error, String.t()}
  def names(path) do
    with {:ok, tokens} <- read(path), do: {:ok, tokens |> Map.keys() |> Enum.sort()}
  end

  @doc "The token stored as `name`."
  @spec fetch(String.t(), String.t()) :: {:ok, Token.t()} | {:error, String.t()}
  def fetch(path, name) do
    with {:ok, tokens} <- read(path) do
      case tokens do
        %{^name => value} -> {:ok, %Token{value: value}}
        _ -> {:error, "no token named #{name} is stored"}
      end
    end
  end

  @doc "Store `token` as `name`, replacing one of that name."
  @spec put(String.t(), String.t(), Token.t()) :: :ok | {:error, String.t()}
  def put(path, name, %Token{value: value}) do
    with {:ok, tokens} <- read(path), do: write(path, Map.put(tokens, name, value))
  end

  @doc "Delete the token `name`."
  @spec delete(String.t(), String.t()) :: :ok | {:error, String.t()}
  def delete(path, name) do
    with {:ok, tokens} <- read(path), do: write(path, Map.delete(tokens, name))
  end

  defp read(path) do
    with {:ok, text} <- File.read(path),
         {:ok, %{} = tokens} <- Jason.decode(text),
         true <- Enum.all?(tokens, fn {_name, value} -> is_binary(value) end) do
      {:ok, tokens}
    else
      {:error, :enoent} -> {:ok, %{}}
      {:error, reason} when is_atom(reason) -> failure("read", path, reason)
      # A decoding error carries the text it could not decode.
      _ -> {:error, "cannot read #{path}: not a JSON object of token by name"}
    end
  end

  # The temporary file is readable by its owner only before the first token
  # goes into it, and the rename keeps that.
  defp write(path, tokens) do
    temporary = path <> ".tmp"

    with :ok <- File.mkdir_p(Path.dirname(path)),
         _ = File.rm(temporary),
         :ok <- File.write(temporary, "", [:exclusive]),
         :ok <- File.chmod(temporary, 0o600),
         :ok <- File.write(temporary, Jason.encode!(tokens)),
         :ok <- File.rename(temporary, path) do
      :ok
    else
      {:error, reason} -> failure("write", path, reason)
    end
  end

  defp failure(action, path, reason),
    do: {:error, "cannot #{action} #{path}: #{:file.format_error(reason)}"}
end
