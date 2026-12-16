defmodule Giulia.Config.JsonText do
  @moduledoc """
  JSON text edited in place: every value of a document with its path and
  its exact position in the text, and the replacement of one value's text
  leaving every other character as it was.

  The configuration files are formatted by hand (blank lines between
  sections, `0.30`, short lists on one line). Decoding and encoding them
  again would rewrite all of that; editing the text of the changed values
  only keeps a saved file identical to the original everywhere else, so
  its diff shows the edit and nothing more.

  A path is the list of object keys and array indices from the root:
  `["heatmap", "weights", "centrality"]`, `["sources", 0, "tool"]`.
  """

  @type path :: [String.t() | non_neg_integer()]
  @type kind :: :object | :array | :string | :number | :boolean | :null
  @type entry :: %{
          path: path(),
          kind: kind(),
          start: non_neg_integer(),
          stop: non_neg_integer(),
          literal: String.t(),
          value: term()
        }

  @doc """
  Every value of `text`, in document order (a container before its
  contents), with its path, kind, byte span (`start` inclusive, `stop`
  exclusive), literal text and decoded value.
  """
  @spec entries(String.t()) :: {:ok, [entry()]} | {:error, String.t()}
  def entries(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, _valid} ->
        {stop, acc} = value(text, skip_ws(text, 0), [], [])
        if skip_ws(text, stop) == byte_size(text), do: {:ok, Enum.reverse(acc)}, else: bad()

      {:error, error} ->
        {:error, Exception.message(error)}
    end
  end

  defp bad, do: {:error, "not a single JSON value"}

  @doc """
  Replace the value at `path` with `literal` (JSON text, checked), leaving
  the rest of `text` unchanged.
  """
  @spec put(String.t(), path(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def put(text, path, literal) do
    with {:ok, _value} <- check_literal(literal),
         {:ok, entries} <- entries(text),
         %{start: start, stop: stop} <- Enum.find(entries, &(&1.path == path)) || not_found(path) do
      {:ok,
       binary_part(text, 0, start) <> literal <> binary_part(text, stop, byte_size(text) - stop)}
    end
  end

  defp check_literal(literal) do
    case Jason.decode(literal) do
      {:ok, value} -> {:ok, value}
      {:error, _} -> {:error, "not a JSON value: #{literal}"}
    end
  end

  defp not_found(path), do: {:error, "no value at #{format_path(path)}"}

  @doc """
  The JSON text of a list of `items` (each already JSON text), laid out as
  the list it replaces (`old`): on one line if `old` was, else one item
  per line with `old`'s indentation.
  """
  @spec list_literal([String.t()], String.t()) :: String.t()
  def list_literal([], _old), do: "[]"

  def list_literal(items, old) do
    case Regex.run(~r/\A\[\s*?\n([ \t]*)\S/, old) do
      [_, indent] ->
        close = old |> String.split("\n") |> List.last() |> leading_ws()
        "[\n" <> Enum.map_join(items, ",\n", &(indent <> &1)) <> "\n" <> close <> "]"

      nil ->
        "[" <> Enum.join(items, ", ") <> "]"
    end
  end

  defp leading_ws(line), do: line |> String.split(~r/\S/, parts: 2) |> hd()

  @doc "A path as written in messages: `/heatmap/weights/centrality`, `/sources[0]/tool`."
  @spec format_path(path()) :: String.t()
  def format_path(path) do
    Enum.map_join(path, fn
      index when is_integer(index) -> "[#{index}]"
      key -> "/" <> key
    end)
  end

  # ---------------------------------------------------------------------------
  # Scanner over a text already known to be valid JSON: returns the offset
  # after the value and the entries found, newest first.
  # ---------------------------------------------------------------------------

  defp value(text, at, path, acc) do
    case :binary.at(text, at) do
      ?{ -> object(text, at, path, acc)
      ?[ -> array(text, at, path, acc)
      ?" -> scalar(text, at, string_end(text, at + 1), :string, path, acc)
      ?t -> scalar(text, at, at + 4, :boolean, path, acc)
      ?f -> scalar(text, at, at + 5, :boolean, path, acc)
      ?n -> scalar(text, at, at + 4, :null, path, acc)
      _ -> scalar(text, at, number_end(text, at), :number, path, acc)
    end
  end

  defp scalar(text, start, stop, kind, path, acc) do
    literal = binary_part(text, start, stop - start)
    {stop, [entry(path, kind, start, stop, literal, Jason.decode!(literal)) | acc]}
  end

  defp object(text, start, path, acc) do
    index = length(acc)
    {stop, acc} = members(text, skip_ws(text, start + 1), path, acc)
    {stop, insert_container(acc, index, path, :object, start, stop, text)}
  end

  defp members(text, at, path, acc) do
    case :binary.at(text, at) do
      ?} ->
        {at + 1, acc}

      ?, ->
        members(text, skip_ws(text, at + 1), path, acc)

      ?" ->
        key_stop = string_end(text, at + 1)
        key = Jason.decode!(binary_part(text, at, key_stop - at))
        colon = skip_ws(text, key_stop)
        {after_value, acc} = value(text, skip_ws(text, colon + 1), path ++ [key], acc)
        members(text, skip_ws(text, after_value), path, acc)
    end
  end

  defp array(text, start, path, acc) do
    index = length(acc)
    {stop, acc} = elements(text, skip_ws(text, start + 1), path, 0, acc)
    {stop, insert_container(acc, index, path, :array, start, stop, text)}
  end

  defp elements(text, at, path, i, acc) do
    case :binary.at(text, at) do
      ?] ->
        {at + 1, acc}

      ?, ->
        elements(text, skip_ws(text, at + 1), path, i, acc)

      _ ->
        {after_value, acc} = value(text, at, path ++ [i], acc)
        elements(text, skip_ws(text, after_value), path, i + 1, acc)
    end
  end

  # The container's entry goes before its contents in document order:
  # `acc` is newest first, so it is placed after the contents found.
  defp insert_container(acc, before_count, path, kind, start, stop, text) do
    {inner, outer} = Enum.split(acc, length(acc) - before_count)
    literal = binary_part(text, start, stop - start)
    inner ++ [entry(path, kind, start, stop, literal, Jason.decode!(literal)) | outer]
  end

  defp entry(path, kind, start, stop, literal, value),
    do: %{path: path, kind: kind, start: start, stop: stop, literal: literal, value: value}

  defp string_end(text, at) do
    case :binary.at(text, at) do
      ?\\ -> string_end(text, at + 2)
      ?" -> at + 1
      _ -> string_end(text, at + 1)
    end
  end

  defp number_end(text, at) do
    if at < byte_size(text) and :binary.at(text, at) in ~c"+-0123456789.eE",
      do: number_end(text, at + 1),
      else: at
  end

  defp skip_ws(text, at) do
    if at < byte_size(text) and :binary.at(text, at) in [?\s, ?\t, ?\n, ?\r],
      do: skip_ws(text, at + 1),
      else: at
  end
end
