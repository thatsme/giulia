defmodule Giulia.Config.Form do
  @moduledoc """
  A configuration file as form fields, and form values back into its
  text, changing only the values that changed (`Giulia.Config.JsonText`).

  Fields, in document order:

    * `:group` — an object, or a list of objects (a heading; `help` is the
      object's `$description`);
    * `:number`, `:string`, `:boolean` — a value;
    * `:lines` — a list of plain values, one per line (text as typed when
      every element is text, else each line a JSON value);
    * `:json` — a `null` or any other value edited as JSON text.

  Keys starting with `$` are not fields (`$description` becomes the help
  of its object). Keys and list elements are neither added nor removed
  here: that is done in the JSON text.
  """

  alias Giulia.Config.JsonText

  @type field :: %{
          id: String.t(),
          path: JsonText.path(),
          kind: :group | :number | :string | :boolean | :lines | :json,
          label: String.t(),
          depth: non_neg_integer(),
          value: String.t() | boolean() | nil,
          help: String.t() | nil
        }

  @doc "The fields of `text`."
  @spec fields(String.t()) :: {:ok, [field()]} | {:error, String.t()}
  def fields(text) do
    with {:ok, entries} <- JsonText.entries(text) do
      {:ok, build(entries)}
    end
  end

  @doc """
  `text` with the values of `params` (field id => submitted value) put in
  place of the fields' current values. Fields not in `params`, or whose
  value did not change, leave their text as it is.
  """
  @spec put_values(String.t(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def put_values(text, params) do
    with {:ok, entries} <- JsonText.entries(text),
         {:ok, changes} <- changes(build(entries), entries, params) do
      {:ok, splice(text, changes)}
    end
  end

  # ---------------------------------------------------------------------------

  defp build(entries) do
    by_path = Map.new(entries, &{&1.path, &1})

    entries
    |> Enum.reject(&(&1.path == [] or hidden?(&1.path) or inside_lines?(&1.path, by_path)))
    |> Enum.map(&field(&1, by_path))
  end

  defp hidden?(path), do: Enum.any?(path, &(is_binary(&1) and String.starts_with?(&1, "$")))

  # Elements of a list shown as lines are not fields of their own.
  defp inside_lines?(path, by_path) do
    path
    |> prefixes()
    |> Enum.any?(fn prefix -> by_path[prefix] && field_kind(by_path[prefix]) == :lines end)
  end

  defp prefixes(path), do: for(n <- 1..(length(path) - 1)//1, do: Enum.take(path, n))

  defp field(entry, by_path) do
    kind = field_kind(entry)

    %{
      id: Integer.to_string(:erlang.phash2(entry.path)),
      path: entry.path,
      kind: kind,
      label: label(entry.path),
      depth: length(entry.path) - 1,
      value: display(kind, entry),
      help: help(entry, by_path)
    }
  end

  defp field_kind(%{kind: :object}), do: :group

  defp field_kind(%{kind: :array, value: [first | _] = list}) when is_map(first),
    do: if(Enum.all?(list, &is_map/1), do: :group, else: :lines)

  defp field_kind(%{kind: :array}), do: :lines
  defp field_kind(%{kind: :null}), do: :json
  defp field_kind(%{kind: kind}), do: kind

  defp label(path) do
    case List.last(path) do
      index when is_integer(index) -> "#{label(Enum.drop(path, -1))} #{index + 1}"
      key -> key
    end
  end

  defp help(%{kind: :object, path: path}, by_path) do
    case by_path[path ++ ["$description"]] do
      %{value: text} when is_binary(text) -> text
      _ -> nil
    end
  end

  defp help(_entry, _by_path), do: nil

  defp display(:group, _entry), do: nil
  defp display(:boolean, entry), do: entry.value
  defp display(:string, entry), do: entry.value
  defp display(:number, entry), do: entry.literal
  defp display(:json, entry), do: entry.literal
  defp display(:lines, entry), do: lines(entry.value)

  defp lines(values) do
    if Enum.all?(values, &is_binary/1),
      do: Enum.join(values, "\n"),
      else: Enum.map_join(values, "\n", &Jason.encode!/1)
  end

  # Field id => new literal for every field whose value changed.
  defp changes(fields, entries, params) do
    by_path = Map.new(entries, &{&1.path, &1})

    Enum.reduce_while(fields, {:ok, []}, fn field, {:ok, acc} ->
      case Map.fetch(params, field.id) do
        {:ok, submitted} when field.kind != :group ->
          case literal(field, normalise(field.kind, submitted), by_path[field.path]) do
            :unchanged -> {:cont, {:ok, acc}}
            {:ok, literal} -> {:cont, {:ok, [{by_path[field.path], literal} | acc]}}
            {:error, message} -> {:halt, {:error, message}}
          end

        _ ->
          {:cont, {:ok, acc}}
      end
    end)
  end

  defp normalise(:boolean, value), do: value in [true, "true", "on"]
  defp normalise(_kind, value) when is_binary(value), do: String.replace(value, "\r\n", "\n")
  defp normalise(_kind, value), do: value

  defp literal(%{value: same}, same, _entry), do: :unchanged

  defp literal(%{kind: :boolean}, value, _entry), do: {:ok, to_string(value)}
  defp literal(%{kind: :string}, value, _entry), do: {:ok, Jason.encode!(value)}

  defp literal(%{kind: :number} = field, value, _entry) do
    trimmed = String.trim(value)

    case Jason.decode(trimmed) do
      {:ok, number} when is_number(number) -> {:ok, trimmed}
      _ -> {:error, "#{JsonText.format_path(field.path)}: #{inspect(value)} is not a number"}
    end
  end

  defp literal(%{kind: :json} = field, value, _entry) do
    trimmed = String.trim(value)

    case Jason.decode(trimmed) do
      {:ok, _} -> {:ok, trimmed}
      _ -> {:error, "#{JsonText.format_path(field.path)}: not a JSON value"}
    end
  end

  defp literal(%{kind: :lines} = field, value, entry) do
    plain? = Enum.all?(entry.value, &is_binary/1)

    value
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce_while({:ok, []}, fn line, {:ok, items} ->
      case item(line, plain?) do
        {:ok, item} ->
          {:cont, {:ok, [item | items]}}

        :error ->
          {:halt, {:error, "#{JsonText.format_path(field.path)}: #{line} is not a JSON value"}}
      end
    end)
    |> case do
      {:ok, items} -> list_change(Enum.reverse(items), entry)
      error -> error
    end
  end

  # The same values as before (whatever the line breaks or spacing) are
  # no change.
  defp list_change(items, entry) do
    if Enum.map(items, &Jason.decode!/1) == entry.value,
      do: :unchanged,
      else: {:ok, JsonText.list_literal(items, entry.literal)}
  end

  defp item(line, true), do: {:ok, Jason.encode!(line)}

  defp item(line, false) do
    case Jason.decode(line) do
      {:ok, _} -> {:ok, line}
      {:error, _} -> :error
    end
  end

  # From the end of the text backwards, so every span still points at its
  # value when it is replaced.
  defp splice(text, changes) do
    changes
    |> Enum.sort_by(fn {entry, _literal} -> entry.start end, :desc)
    |> Enum.reduce(text, fn {entry, literal}, acc ->
      binary_part(acc, 0, entry.start) <>
        literal <> binary_part(acc, entry.stop, byte_size(acc) - entry.stop)
    end)
  end
end
